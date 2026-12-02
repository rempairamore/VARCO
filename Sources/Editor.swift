import SwiftUI
import AppKit

/// The profile editor. The fields and what is wrong with them are in
/// Sources/ProfileForm.swift; every problem is shown under its field while the user
/// types, and Save is available only when there is none.
struct Editor: View {
    @EnvironmentObject var m: Model
    @Environment(\.dismiss) var dismiss
    private typealias Field = ProfileForm.Field
    @FocusState private var focus: Field?
    @State private var form: ProfileForm
    /// The fields the user has been in and left. An empty field is pointed out
    /// quietly until then, and in the error colour afterwards.
    @State private var visited = Set<Field>()
    @State private var lastFocus: Field?
    /// What a save that was tried ran into.
    @State private var error = ""
    /// A login typed here. The saved one is never loaded into this view.
    @State private var login = VPNLogin()
    private enum LoginMode {
        /// Nothing is saved: the fields are there to be filled in, or left empty.
        case entering
        /// A login is saved and stays as it is.
        case saved
        /// The saved login is replaced by what is typed.
        case replacing
        /// The saved login is removed.
        case removing
    }
    @State private var loginMode: LoginMode

    init(profile: Profile, loginIssue: LoginIssue? = nil) {
        _form = State(initialValue: ProfileForm(profile))
        let saved = profile.usesKeychain == true
        // A login that is known to be out of reach is asked for again right away.
        let lost = loginIssue == .unreadable || loginIssue == .missing
        _loginMode = State(initialValue: saved ? (lost ? .replacing : .saved) : .entering)
    }

    private var isNew: Bool { !m.profiles.contains { $0.id == form.profile.id } }

    private var title: String {
        guard isNew else { return "Edit profile" }
        return form.profile.kind == .door ? "New knocking profile" : "New profile"
    }

    /// What is wrong with the login as it is typed.
    private var loginIssues: [Field: ProfileForm.Issue] {
        guard form.profile.kind == .openvpn, loginMode == .entering || loginMode == .replacing else { return [:] }
        var found: [Field: ProfileForm.Issue] = [:]
        found[.username] = ProfileForm.loginIssue(login.username)
        found[.password] = ProfileForm.loginIssue(login.password)
        if loginMode == .replacing && login.isEmpty {
            found[.username] = ProfileForm.Issue(message: "Enter the new login, or keep the saved one.", missing: true)
        }
        return found
    }

    /// One field with its label and, under it, what is wrong with it.
    private func input<V: View>(_ title: String, _ field: Field, _ issues: [Field: ProfileForm.Issue],
                                @ViewBuilder content: () -> V) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            LabeledContent {
                content()
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.leading)
                    .foregroundStyle(.primary)
                    .tint(Color.accentColor)
                    .focused($focus, equals: field)
                    .overlay {
                        RoundedRectangle(cornerRadius: 5)
                            .strokeBorder(focus == field ? Color.accentColor : Color.clear, lineWidth: 2)
                            .allowsHitTesting(false)
                    }
                    .accessibilityLabel(Text(title))
            } label: { Text(title) }
            if let issue = issues[field] {
                FieldIssue(title: title, issue: issue, loud: !issue.missing || visited.contains(field))
            }
        }
    }

    @ViewBuilder private func loginSection(_ issues: [Field: ProfileForm.Issue]) -> some View {
        Section("OpenVPN authentication · Optional") {
            if let issue = m.loginIssues[form.profile.id] {
                IssueLine(text: issue.advice)
            }
            switch loginMode {
            case .saved:
                LabeledContent("Login") {
                    HStack {
                        Text("Saved in Keychain").foregroundStyle(.secondary)
                        Button("Replace…") { loginMode = .replacing; focus = .username }
                        Button("Remove") { loginMode = .removing }
                    }
                }
            case .removing:
                LabeledContent("Login") {
                    HStack {
                        Text("Removed when you save").foregroundStyle(.secondary)
                        Button("Keep it") { loginMode = .saved }
                    }
                }
            case .entering, .replacing:
                input("Auth Username", .username, issues) {
                    TextField("Auth Username", text: $login.username)
                }
                input("Auth Password", .password, issues) {
                    SecureField("Auth Password", text: $login.password)
                }
                if loginMode == .replacing {
                    HStack {
                        Text("Replaces the login saved in Keychain.").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("Keep the saved login") { login = VPNLogin(); loginMode = .saved }
                        Button("Remove it") { login = VPNLogin(); loginMode = .removing }
                    }
                } else {
                    Text("Stored in Keychain for this profile. Leave both fields empty for a profile without a login.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder private func knockFields(_ issues: [Field: ProfileForm.Issue]) -> some View {
        input("Knock host", .host, issues) {
            TextField("Knock host", text: $form.profile.host, prompt: Text("vpn.example.org"))
        }
        input("Check host (defaults to knock host)", .checkHost, issues) {
            TextField("Check host (defaults to knock host)",
                      text: Binding(get: { form.profile.checkHost ?? "" }, set: { form.profile.checkHost = $0 }))
        }
        input("Protected TCP check port", .port, issues) {
            TextField("Protected TCP check port", text: $form.port)
        }
        input("Port sequence", .sequence, issues) {
            TextField("Port sequence", text: $form.profile.sequence, prompt: Text("1234:tcp, 5678:udp"))
        }
        input("Delay between ports (ms)", .interval, issues) {
            TextField("Delay between ports (ms)", text: $form.interval)
        }
        input("Delay after knocking (ms)", .pause, issues) {
            TextField("Delay after knocking (ms)", text: $form.pause)
        }
    }

    @ViewBuilder private func doorFields(_ issues: [Field: ProfileForm.Issue]) -> some View {
        Toggle("Check periodically", isOn: Binding(get: { form.profile.checksEnabled }, set: { form.profile.periodicChecks = $0 }))
        if form.profile.checksEnabled {
            input("Check every (minutes)", .minutes, issues) {
                TextField("Check every (minutes)", text: $form.minutes)
            }
            Toggle("Automatically reopen if closed", isOn: Binding(get: { form.profile.autoReopen == true }, set: { form.profile.autoReopen = $0 }))
        }
        Toggle("Open when VARCO starts", isOn: Binding(get: { form.profile.openOnLaunch == true }, set: { form.profile.openOnLaunch = $0 }))
    }

    var body: some View {
        let issues = form.issues.merging(loginIssues) { _, login in login }
        VStack(spacing: 0) {
            Form {
                Text(title).font(.title2.bold())
                input("Name", .name, issues) {
                    TextField("Name", text: $form.profile.name)
                }
                ProfileLookPicker(profile: $form.profile)
                if form.profile.kind == .openvpn { loginSection(issues) }
                if form.profile.kind != .door { Toggle("Knock before connecting", isOn: $form.profile.knocking) }
                if form.profile.knocking { knockFields(issues) }
                if form.profile.kind == .door { doorFields(issues) }
            }
            .formStyle(.grouped)
            Divider()
            // Outside the form, so that the buttons never scroll out of sight.
            HStack(alignment: .firstTextBaseline) {
                if !error.isEmpty {
                    Text(error).foregroundStyle(Theme.error).fixedSize(horizontal: false, vertical: true)
                } else if !issues.isEmpty {
                    Text("Complete the marked fields to save.").foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { save() }.keyboardShortcut(.defaultAction)
                    .disabled(!issues.isEmpty)
                    .help(issues.isEmpty ? "Save this profile" : "Complete the marked fields to save.")
            }
            .font(.callout).padding(.horizontal, 20).padding(.vertical, 12)
        }
        .frame(width: 560, height: 640)
        .draculaSurface()
        .onChange(of: focus) { now in
            if let lastFocus { visited.insert(lastFocus) }
            lastFocus = now
        }
        .onAppear {
            // A login bound to a macOS VPN service is stored for this profile alone
            // once the profile is saved (`LoginPlan`). Nothing is read from the
            // Keychain to open this sheet.
            form.profile.systemService = nil
        }
    }

    private func save() {
        // Without the spaces around names and hosts, and with the numbers read.
        guard let edited = form.result, loginIssues.isEmpty else { return }
        do {
            let change: LoginChange
            switch loginMode {
            case .saved: change = .keep
            case .removing: change = .remove
            case .replacing: change = .replace(login)
            case .entering: change = login.isEmpty ? .keep : .replace(login)
            }
            if let original = m.profiles.first(where: { $0.id == edited.id }),
               let oldService = original.systemService, oldService != edited.systemService,
               original.usesKeychain == true, change != .remove {
                let confirm = NSAlert()
                confirm.messageText = "Use the saved login with this profile from now on?"
                confirm.addButton(withTitle: "Save")
                confirm.addButton(withTitle: "Cancel")
                guard confirm.runModal() == .alertFirstButtonReturn else { return }
            }
            try m.update(edited, login: change)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// What is wrong with one field, under the field.
private struct FieldIssue: View {
    let title: String
    let issue: ProfileForm.Issue
    /// In the error colour. An empty field the user has not been in yet is only noted.
    let loud: Bool

    var body: some View {
        Text(issue.message)
            .font(.caption)
            .foregroundStyle(loud ? Theme.error : Color.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .accessibilityLabel(title + ": " + issue.message)
    }
}

/// The symbol and the colour of a profile, chosen from `ProfileLook`.
private struct ProfileLookPicker: View {
    @Binding var profile: Profile

    var body: some View {
        let icon = ProfileLook.icon(profile)
        let tint = ProfileLook.tint(profile)
        LabeledContent {
            VStack(alignment: .leading, spacing: 10) {
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(30), spacing: 6), count: 10), alignment: .leading, spacing: 6) {
                    ForEach(ProfileLook.icons, id: \.self) { symbol in
                        Button { profile.icon = symbol } label: {
                            Image(systemName: symbol)
                                .font(.system(size: 13, weight: .medium))
                                .frame(width: 30, height: 30)
                                .foregroundStyle(symbol == icon ? Color.white : Color.primary)
                                .background(symbol == icon ? ProfileBadge.colour(tint) : Color.primary.opacity(0.06),
                                            in: RoundedRectangle(cornerRadius: 7))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(ProfileLookPicker.name(symbol))
                        .accessibilityLabel("Icon: " + ProfileLookPicker.name(symbol))
                        .accessibilityAddTraits(symbol == icon ? .isSelected : [])
                    }
                }
                HStack(spacing: 8) {
                    ForEach(ProfileLook.tints, id: \.self) { name in
                        Button { profile.tint = name } label: {
                            Circle().fill(ProfileBadge.colour(name))
                                .frame(width: 18, height: 18)
                                .overlay(Circle().strokeBorder(Color.primary.opacity(name == tint ? 0.85 : 0), lineWidth: 2).padding(-4))
                                .padding(4)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .help(name.capitalized)
                        .accessibilityLabel("Colour: " + name)
                        .accessibilityAddTraits(name == tint ? .isSelected : [])
                    }
                }
            }
        } label: {
            HStack(spacing: 10) {
                Text("Icon")
                ProfileBadge(icon: icon, tint: tint, size: 28)
            }
        }
    }

    /// The symbol name in words, for the tooltip and VoiceOver.
    static func name(_ symbol: String) -> String {
        let words = symbol.split(separator: ".").filter { !["fill", "2"].contains($0) }
        return words.joined(separator: " ").capitalized
    }
}
