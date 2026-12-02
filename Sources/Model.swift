import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class Model: ObservableObject {
    @Published var profiles: [Profile] = []
    @Published var tools = Installation()
    @Published var diagnosis = "Checking Homebrew…"
    @Published var scanning = false
    /// What the profiles window has to say about the list as a whole: the result of an
    /// import, a profile that could not be removed, a list that could not be read. The
    /// window shows it as an alert and clears it. What went wrong with one profile is
    /// never here: a VPN has `lastFailure`, a door the issue of its monitor.
    @Published var notice = ""
    /// The phase and the message of the session, or `idle`. Assigned through `show`
    /// only, so that observers hear about changes and not about every poll.
    @Published private(set) var status = SessionStatus.idle
    var phase: SessionPhase { status.phase }
    var message: String { status.message }
    var door: DoorState { DoorState(active: active, phase: phase) }
    /// How the last session, or the last attempt to connect, went wrong. It stays
    /// until the next connect or until the user dismisses it.
    @Published private(set) var lastFailure: SessionFailure?
    /// The last failure when no profile pane or popover row can show it, because its
    /// profile is no longer in the list.
    var unlistedFailure: SessionFailure? {
        guard let failure = lastFailure, active == nil,
              !profiles.contains(where: { $0.id == failure.profile }) else { return nil }
        return failure
    }
    /// Since when the tunnel has been confirmed without a break, while it is.
    @Published private(set) var connectedSince: Date?
    /// The tunnel of this session was confirmed at least once.
    private var confirmed = false
    /// When this session was started, to find its lines in the log of the VPN service.
    private var sessionStarted: Date?
    /// The session was found running when the app started.
    private var restored = false
    /// The state of the VPN service as last asked. Nil while the answer is awaited.
    @Published private(set) var service: ServiceState?
    /// What the installed package put in the runtime. Nil until it was looked at.
    @Published private(set) var runtime: RuntimeSnapshot?
    /// Notification Centre. Permission is asked for the first time there is something
    /// that could be worth a notification: a connect, or a door that is watched.
    let notifier = Notifier()
    /// Why a profile cannot be used right now, by profile. See `updateAvailability`.
    @Published private(set) var unavailable: [UUID: String] = [:]
    /// The app was asked to quit and answers when the session has ended, or when
    /// `StopPatience.quitAfter` has passed.
    @Published private(set) var quitPending = false
    private var quitRequested: TimeInterval?
    @Published var active: UUID?
    @Published var custom = UserDefaults.standard.string(forKey: "brew") ?? ""
    let log = ActivityLog()
    let doors = DoorMonitor()
    private var logOffset: UInt64 = 0
    private var launchDoorsPending = true
    private let fm = FileManager.default
    private static let home = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("VarcoVPN", isDirectory: true)
    private let root = Model.home
    /// profiles.json. See Sources/ProfileStore.swift for what it keeps of a list it
    /// could not read completely.
    private var store = ProfileFile(url: Model.home.appendingPathComponent("profiles.json"))
    /// The profile the last import added or updated, for the window to select.
    @Published private(set) var lastImported: UUID?
    /// What a connect found wrong with the saved login of a profile, for Edit to say.
    @Published private(set) var loginIssues: [UUID: LoginIssue] = [:]
    private var timer: Timer?
    private var activation: NSObjectProtocol?
    private var session: URL?
    /// The worker of the session as the app started it. Nil for a session of a version
    /// that did not record it.
    private var identity: SessionIdentity?
    /// When the disconnect was asked for, and whether the worker was already signalled.
    private var stopRequested: TimeInterval?
    private var workerSignalled = false
    /// A connect that is still asking launchd about the service. No session exists yet.
    private var preparation: UUID?
    /// A session exists that no profile in the list stands for, so no row offers its
    /// Disconnect.
    var hasUnlistedSession: Bool {
        session != nil && !profiles.contains { $0.id == active }
    }
    private var serviceCheck = UUID()
    /// Asks macOS about the VPN service, for Settings. The answer arrives in `service`.
    func checkService() {
        let token = UUID()
        serviceCheck = token
        service = nil
        Task {
            // launchctl is a subprocess: never wait for it on the main thread.
            let state = await Task.detached { ServiceRegistration.state() }.value
            if serviceCheck == token { service = state }
        }
    }

    /// Looks at what the installed package put in the runtime, away from the main thread.
    func checkRuntime() {
        Task {
            let snapshot = await Task.detached { RuntimeSnapshot.take() }.value
            if runtime != snapshot { runtime = snapshot }
        }
    }

    /// What Engines and knock shows: the packaged engines and Homebrew's knock. None of
    /// it waits on the main thread. The VPN service pane asks `checkService` itself.
    func checkInstallation() {
        checkRuntime()
        refresh()
    }

    /// The engines as Settings lists them. A lookup in what the checks found: views
    /// may call it from `body`.
    var engines: [EngineStatus] {
        guard let runtime else { return [] }
        return [Kind.openvpn, Kind.wireguard].map { EngineStatus(kind: $0, runtime: runtime, homebrew: tools.versions) }
    }
    private var scanID = UUID()
    /// False when the list file exists and could not be read at all. Nothing is
    /// written then: the next save would replace profiles that are only out of reach.
    private var profilesReadable = true
    init() {
        doors.record = { [weak self] profile, message in self?.log.record(profile, message, category: LogBook.door) }
        doors.notify = { [weak self] profile, event, detail in
            switch event {
            case .closed:
                self?.notifier.post(UserNotice.doorClosed(profile: profile.name, id: profile.id, detail: detail))
            case .notOpened:
                self?.notifier.post(UserNotice.doorNotOpened(profile: profile.name, id: profile.id, detail: detail))
            }
        }
        doors.knock = { [weak self] in self?.tools.binaries["knock"] ?? "" }
        do {
            try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            profiles = try store.load()
            notice = store.remark ?? ""
        } catch {
            profilesReadable = false
            notice = "The profile list could not be read, so profiles cannot be added or changed for now. Quit and reopen VARCO to try again. (" + error.localizedDescription + ")"
        }
        if let saved = UserDefaults.standard.string(forKey: "session"), UUID(uuidString: saved) != nil {
            session = root.appendingPathComponent(saved)
            restored = true
            active = read("profile").flatMap(UUID.init(uuidString:))
            // For the notice and the log, should the session turn out to have ended.
            confirmed = recordedConnection() != nil
            sessionStarted = (try? fm.attributesOfItem(atPath: root.appendingPathComponent(saved).path))?[.creationDate] as? Date
            identity = content(SessionIdentity.fileName).flatMap { SessionIdentity(fileContent: $0) }
            // A session that outlived the app needs nothing from the Keychain: the
            // service already holds its login.
            reconcile(restoring: true)
        }
        // The path of knock from the last scan serves until this one ends: a slow or
        // hung brew must not keep the knocking profiles waiting.
        if let remembered = UserDefaults.standard.string(forKey: Model.knockKey), fm.isExecutableFile(atPath: remembered) {
            tools.binaries["knock"] = remembered
        }
        // Called directly, not through a Task: a main-actor job is not served while an
        // alert or a quit runs its own loop from inside another one, and the answer to a
        // quit comes from this poll. The timer is on the main run loop.
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        // The common modes, not only the default one: the session is followed also
        // while a sheet, an alert, an open panel or a menu runs the loop.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        // The user may have installed the package or moved a file in the meantime.
        activation = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.updateAvailability() }
        }
        refresh()
        if tools.binaries["knock"] != nil { startLaunchDoors() }
    }
    private static let knockKey = "knock"
    /// A file of the session as it is. `SessionStatus` reads the status from this.
    private func content(_ file: String) -> String? {
        guard let url = session?.appendingPathComponent(file) else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }
    private func read(_ file: String) -> String? {
        content(file)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private func exists(_ file: String) -> Bool {
        guard let url = session?.appendingPathComponent(file) else { return false }
        return fm.fileExists(atPath: url.path)
    }
    /// Publishes a status only when the phase or the message changed, and keeps the
    /// time since which the tunnel is confirmed.
    private func show(_ new: SessionStatus) {
        if new.phase == .connected {
            confirmed = true
            if connectedSince == nil { connectedSince = (restored ? recordedConnection() : nil) ?? Date() }
        } else {
            // Reconnecting and stalled are reported only after a first confirmation.
            if new.phase == .reconnecting || new.phase == .stalled { confirmed = true }
            if connectedSince != nil { connectedSince = nil }
        }
        if status != new { status = new }
    }

    /// Since when a session that was found running has been connected, as its event
    /// log says. Read once, when the first status of that session is shown.
    private func recordedConnection() -> Date? {
        guard let events = content("events") else { return nil }
        return SessionEvent.connectedSince(in: events.components(separatedBy: "\n"))
    }
    func refresh() {
        let path = custom.trimmingCharacters(in: .whitespacesAndNewlines)
        UserDefaults.standard.set(path, forKey: "brew")
        let token = UUID()
        scanID = token
        scanning = true
        updateAvailability()
        Task {
            let result = await Task.detached { Result { try Installation.scan(path) } }.value
            guard token == scanID else { return }
            scanning = false
            switch result {
            case .success(let scan):
                tools = scan; diagnosis = scan.brew
                UserDefaults.standard.set(scan.binaries["knock"], forKey: Model.knockKey)
            case .failure(let error):
                // A scan that failed or ran out of time says nothing about knock: keep
                // a path that still works.
                var kept = Installation()
                if let knock = tools.binaries["knock"], fm.isExecutableFile(atPath: knock) { kept.binaries["knock"] = knock }
                tools = kept; diagnosis = error.localizedDescription
            }
            updateAvailability()
            startLaunchDoors()
        }
    }
    /// Once per launch: the doors that open when VARCO starts, and the monitors of the
    /// profiles with periodic checks. A monitor that was not asked to open knocks only
    /// for a profile that reopens by itself.
    private func startLaunchDoors() {
        guard launchDoorsPending else { return }
        launchDoorsPending = false
        for p in profiles where p.kind == .door {
            if p.openOnLaunch == true {
                startDoor(p, open: true, attended: false)
            } else if p.checksEnabled {
                startDoor(p, open: false, attended: false)
            }
        }
    }
    func save(_ items: [Profile]) throws {
        guard profilesReadable else {
            throw Problem("The profile list could not be read when VARCO started, so it is left as it is. Quit and reopen VARCO to try again.")
        }
        if let kept = try store.save(items) {
            log.record("VARCO", "The damaged profile list was kept as " + kept.lastPathComponent + ".")
        }
        profiles = items
        updateAvailability()
    }
    /// Saves an edited or a new profile. The login is touched only as `change` says:
    /// keeping it reads nothing from the Keychain (`LoginPlan`).
    func update(_ profile: Profile, login change: LoginChange = .keep) throws {
        let current = profiles.first { $0.id == profile.id }
        let saved = current?.usesKeychain == true
        let bound = current?.systemService != nil || loginIssues[profile.id] == .bound
        let plan = try LoginPlan.make(change, kind: profile.kind, saved: saved, bound: bound)
        var edited = profile
        edited.usesKeychain = plan.usesKeychain
        if active == profile.id {
            // The views disable Edit for the connected profile, but a sheet opened
            // before the connection can still be saved. Only the name, icon and
            // colour may change.
            guard let current, edited.differsOnlyInAppearance(from: current), plan.step == .nothing else {
                throw Problem("Disconnect this profile before changing its settings.")
            }
        }
        var item: BoundLogin?
        switch plan.step {
        case .nothing, .delete:
            break
        case .write(let login):
            item = BoundLogin(service: edited.systemService, login: login)
        case .rebind:
            guard let stored = try? Vault.read(profile.id) else {
                throw Problem("The saved login could not be read from the Keychain. Choose Replace… and enter it again.")
            }
            item = BoundLogin(service: edited.systemService, login: stored.login)
        }
        // The list first: when it cannot be saved, nothing else has changed.
        let before = profiles
        if current != nil {
            try save(profiles.map { $0.id == profile.id ? edited : $0 })
        } else {
            try save(profiles + [edited])
        }
        if let item {
            do {
                try Vault.write(item, for: profile.id)
            } catch {
                // The list must not promise a login that was not stored.
                try? save(before)
                throw error
            }
        }
        if plan.step == .delete { forgetLogin(edited) }
        if plan.step != .nothing { loginIssues[profile.id] = nil }
        if edited.kind == .door {
            // The saved settings decide: a profile with periodic checks is watched
            // from now on, without knocking unless it reopens by itself.
            doors.stop(profile.id)
            if edited.checksEnabled { startDoor(edited, open: false, attended: false) }
        }
    }

    /// Removes a profile. It never depends on the Keychain: the profile goes first, and
    /// a login that cannot be removed with it is only reported in the log.
    func remove(_ target: Profile) throws {
        // A confirmation opened before the connection can still be answered.
        guard active != target.id else { throw Problem("Disconnect this profile before removing it.") }
        try save(profiles.filter { $0.id != target.id })
        doors.stop(target.id)
        // A failure of a profile that is gone has nowhere to be shown.
        if lastFailure?.profile == target.id { dismissFailure() }
        if target.kind == .openvpn { forgetLogin(target) }
        loginIssues[target.id] = nil
        if target.path == configurationURL(target).path { try? fm.removeItem(at: configurationURL(target)) }
    }

    /// Deletes the Keychain item of a profile that no longer uses it.
    private func forgetLogin(_ profile: Profile) {
        do {
            try Vault.write(nil, for: profile.id)
        } catch {
            log.record(profile.name, "The saved login could not be removed from the Keychain. VARCO no longer uses it; it can be deleted in Keychain Access (“VARCO · OpenVPN”). " + error.localizedDescription)
        }
    }

    func importFiles() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ConfigurationCheck.importableExtensions.compactMap { UTType(filenameExtension: $0) }
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        importFiles(panel.urls)
    }

    /// Imports the given files, from the open panel or dropped on the window. Every
    /// file that did not simply become a new profile gets a line in the notice.
    func importFiles(_ urls: [URL]) {
        var remarks: [String] = []
        for url in urls {
            do {
                if let remark = try importFile(url) { remarks.append(url.lastPathComponent + " · " + remark) }
            } catch {
                remarks.append(url.lastPathComponent + " · " + error.localizedDescription)
            }
        }
        notice = remarks.joined(separator: "\n")
    }

    /// Imports one file. Returns what the user should know about it, or nil when it
    /// became a new profile. A file that was imported before can update its profile.
    private func importFile(_ url: URL) throws -> String? {
        guard ConfigurationCheck.importableExtensions.contains(url.pathExtension.lowercased()) else {
            throw Problem("Only .ovpn and .conf files can be imported.")
        }
        let text = try ConfigurationCheck.text(of: Data(contentsOf: url))
        // The content decides: an OpenVPN profile is often named .conf.
        let kind = ConfigurationCheck.kind(of: text, pathExtension: url.pathExtension)
        let folder = url.deletingLastPathComponent()
        let known = profiles.first { $0.kind != .door && ConfigurationCheck.samePath($0.sourcePath ?? $0.path, url.path) }
        guard let existing = known else {
            let profile = Profile(name: url.deletingPathExtension().lastPathComponent, path: url.path, kind: kind)
            try storeConfiguration(profile, text: text, companions: folder)
            lastImported = profile.id
            return nil
        }
        let name = "“" + existing.name + "”"
        if existing.path == url.path {
            // A profile of an older version that has no private copy.
            return "Already imported as " + name + ", which reads this file directly."
        }
        guard existing.kind == kind else {
            throw Problem("Already imported as the " + existing.kind.title + " profile " + name + ", but the file now holds a " + kind.title + " configuration. Remove that profile to import the file again.")
        }
        if (try? String(contentsOfFile: existing.path, encoding: .utf8)) == text {
            return "Already imported as " + name + ". The file has not changed since."
        }
        guard active != existing.id else {
            throw Problem("Already imported as " + name + ". Disconnect it before updating its configuration.")
        }
        // Checked before the question: a file that cannot be used is not worth asking about.
        try ConfigurationCheck.verify(text, kind: kind, companions: folder)
        guard confirmUpdate(of: existing, from: url.lastPathComponent) else {
            return "Already imported as " + name + ". Its configuration was left as it is."
        }
        try storeConfiguration(existing, text: text, companions: folder)
        lastImported = existing.id
        return "The configuration of " + name + " was updated."
    }

    private func confirmUpdate(of profile: Profile, from file: String) -> Bool {
        let question = NSAlert()
        question.messageText = "“" + file + "” is already imported as “" + profile.name + "”."
        question.informativeText = "Update the configuration of that profile with the content of this file? Its name, login and knocking settings stay as they are."
        question.addButton(withTitle: "Update")
        question.addButton(withTitle: "Skip")
        NSApp.activate(ignoringOtherApps: true)
        return question.runModal() == .alertFirstButtonReturn
    }

    private func configurationURL(_ profile: Profile) -> URL {
        root.appendingPathComponent("Configurations", isDirectory: true)
            .appendingPathComponent(profile.id.uuidString)
            .appendingPathExtension(profile.kind == .wireguard ? "conf" : "ovpn")
    }

    /// The folder in which the files an OpenVPN profile names are looked up: the one
    /// the profile was imported from while it exists, otherwise the profile's own.
    /// `start` records the same folder for vpn-launch.
    private func companionFolder(_ profile: Profile) -> URL {
        if let source = profile.sourcePath {
            let folder = URL(fileURLWithPath: source).deletingLastPathComponent()
            if fm.fileExists(atPath: folder.path) { return folder }
        }
        return URL(fileURLWithPath: profile.path).deletingLastPathComponent()
    }

    /// Stores the configuration of a profile as its private copy, after the check the
    /// service will apply on Connect (`ConfigurationCheck.verify`). Throws
    /// `ConfigurationProblem` with the line when the service would refuse it.
    func storeConfiguration(_ profile: Profile, text original: String, companions: URL? = nil) throws {
        guard profile.kind != .door, active != profile.id else {
            throw Problem("Disconnect this profile before editing its configuration.")
        }
        let text = ConfigurationCheck.normalised(original)
        try ConfigurationCheck.verify(text, kind: profile.kind, companions: companions ?? companionFolder(profile))
        let url = configurationURL(profile)
        let directory = url.deletingLastPathComponent()
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let temp = directory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: temp) }
        try Data(text.utf8).write(to: temp, options: .withoutOverwriting)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temp.path)
        guard rename(temp.path, url.path) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        if profile.path == url.path {
            updateAvailability()
            return
        }
        var edited = profile
        edited.sourcePath = profile.path
        edited.path = url.path
        do {
            if profiles.contains(where: { $0.id == profile.id }) {
                try save(profiles.map { $0.id == profile.id ? edited : $0 })
            } else { try save(profiles + [edited]) }
        } catch {
            try? fm.removeItem(at: url)
            throw error
        }
    }

    /// Why this profile cannot be used right now, or nil. Views call this from `body`,
    /// so it only looks up what `updateAvailability` found: it never touches the disk.
    func whyUnavailable(_ p: Profile) -> String? { unavailable[p.id] }

    /// Checks every profile again. Called whenever the answer can change: the profile
    /// list, a dependency scan, a saved configuration, the app coming to the front and
    /// the popover or the window opening.
    func updateAvailability() {
        var found: [UUID: String] = [:]
        for profile in profiles {
            if let issue = availabilityIssue(profile) { found[profile.id] = issue }
        }
        if found != unavailable { unavailable = found }
    }

    /// The check itself. It asks the file system, so it is not for a view's `body`.
    private func availabilityIssue(_ p: Profile) -> String? {
        if p.knocking, !Profile.portRange.contains(p.checkPort ?? 0) { return "Edit profile to set the protected TCP check port." }
        // Only the first scan of an installation has to be waited for: afterwards the
        // path of knock is known while Homebrew is asked again.
        let knockUnknown = scanning && tools.binaries["knock"] == nil
        if p.kind == .door {
            if !p.knocking { return nil }
            if knockUnknown { return "Checking knock…" }
            return nil
        }
        if p.knocking && knockUnknown { return "Checking knock…" }
        if !fm.isExecutableFile(atPath: RuntimeManifest.executable(for: p.kind)) {
            return "The installed VARCO does not include " + p.kind.title + ". Install it with Homebrew, then build and install VARCO again."
        }
        if !fm.isReadableFile(atPath: p.path) { return "The configuration file of this profile is missing or cannot be read." }
        return nil
    }
    /// "Open now": check the door and knock when it is closed. A profile with periodic
    /// checks is watched from then on.
    func activateDoor(_ p: Profile) { startDoor(p, open: true, attended: true) }

    /// Starts the monitor of a door. `attended`: the user asked for it in person. What
    /// keeps a door from starting is shown where its result would be, and logged.
    private func startDoor(_ p: Profile, open: Bool, attended: Bool) {
        do {
            if let issue = availabilityIssue(p) {
                updateAvailability()
                throw Problem(issue)
            }
            let ports = try p.ports()
            if p.checksEnabled || !attended { notifier.prepare() }
            doors.start(p, ports: ports, open: open, attended: attended)
        } catch {
            doors.report(error.localizedDescription, for: p.id)
            log.record(p.name, error.localizedDescription, category: LogBook.door)
        }
    }

    /// Records why a connect did not come about, for the pane and the popover row of the
    /// profile.
    private func fail(_ p: Profile, _ message: String, remedy: SessionFailure.Remedy? = nil) {
        log.record(p.name, message)
        lastFailure = SessionFailure(profile: p.id, message: message, date: Date(), remedy: remedy)
    }

    /// Forgets the last failure: the user has seen it.
    func dismissFailure() {
        lastFailure = nil
        if active == nil { show(.idle) }
    }

    /// Connects the profile of the last failure again.
    func retryFailure() {
        guard let profile = profiles.first(where: { $0.id == lastFailure?.profile }) else { return }
        connect(profile)
    }

    func connect(_ p: Profile) {
        guard session == nil, preparation == nil else {
            // The views disable Connect meanwhile and say why; this is for a click
            // that was already on its way.
            log.record(p.name, phase == .stopping
                ? "The VPN is still disconnecting. Try again in a moment."
                : "Disconnect the current VPN before you connect another one.")
            return
        }
        // A new attempt: what went wrong before no longer applies.
        lastFailure = nil
        notifier.prepare()
        if let issue = availabilityIssue(p) {
            updateAvailability()
            fail(p, issue)
            return
        }
        // launchd is asked through launchctl, a subprocess: away from the main thread.
        // Until it answers the profile counts as the active one, so that it can be
        // cancelled and nothing else can be started.
        let token = UUID()
        preparation = token
        active = p.id
        show(SessionStatus(phase: .connecting, message: "Checking the VPN service…"))
        Task {
            let state = await Task.detached { ServiceRegistration.state() }.value
            service = state
            guard preparation == token else { return }
            preparation = nil
            if state == .ready {
                start(p)
                return
            }
            active = nil
            show(.idle)
            if let detail = state.detail { log.record(p.name, detail) }
            fail(p, state.message, remedy: state.canBeAllowed ? .loginItems : nil)
        }
    }

    /// Starts the session worker for a profile whose service was found ready.
    private func start(_ p: Profile) {
        var work: URL?
        do {
            log.record(p.name, "Connection requested")
            let ports = try p.ports()
            // The check of the service, before the port check and the knock: a profile
            // it would refuse must not get as far as knocking.
            let text: String
            do {
                text = try ConfigurationCheck.storedText(atPath: p.path)
                try ConfigurationCheck.verify(text, kind: p.kind, companions: companionFolder(p))
            } catch let problem as ConfigurationProblem {
                throw Problem("The configuration of this profile cannot be used. " + problem.localizedDescription + " Change it with Edit configuration…")
            }
            if p.kind == .openvpn, p.usesKeychain != true, ConfigurationCheck.needsLogin(text) {
                throw Problem("This OpenVPN profile requires a login. Open Edit and save your Auth Username and Auth Password.")
            }
            guard let runner = Bundle.main.url(forResource: "session", withExtension: "sh") else {
                throw Problem("The connection component is missing.")
            }
            let dir = root.appendingPathComponent(UUID().uuidString)
            try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            work = dir
            if p.kind == .openvpn, p.sourcePath != nil {
                // Where vpn-launch looks up the files the profile names; without this
                // file it takes the folder of the profile, as `companionFolder` does.
                let base = companionFolder(p).path
                if base != URL(fileURLWithPath: p.path).deletingLastPathComponent().path {
                    try base.write(to: dir.appendingPathComponent("configuration-base"), atomically: true, encoding: .utf8)
                }
            }
            try p.id.uuidString.write(to: dir.appendingPathComponent("profile"), atomically: true, encoding: .utf8)
            // The login travels on the standard input of session.sh, which hands it to
            // vpn-launch and to nothing else. It is never an argument or a file.
            var login: Data?
            defer {
                // Handed over or not, the copy made here is overwritten.
                let count = login?.count ?? 0
                login?.resetBytes(in: 0..<count)
            }
            if p.kind == .openvpn && p.usesKeychain == true {
                let saved = try savedLogin(p)
                login = try LoginPrompt.payload(saved)
                // Tells vpn-launch that a login is waiting on its standard input.
                try Data().write(to: dir.appendingPathComponent("auth-request"))
            }
            var tunnelProfile = p.path
            if p.kind == .wireguard {
                // The authorized worker may have different access to Downloads or iCloud.
                let local = dir.appendingPathComponent("wireguard.conf")
                try Data(contentsOf: URL(fileURLWithPath: p.path)).write(to: local, options: .atomic)
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: local.path)
                tunnelProfile = local.path
            }
            let args = [runner.path, dir.path, p.kind.rawValue, tunnelProfile,
                        p.knocking ? p.host : "", String(p.interval), String(p.pause),
                        tools.binaries["knock"] ?? ""] + p.probeArgs + ports
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = args
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            var input: Pipe?
            if let login {
                // Written before the worker exists and while this process still holds the
                // reading end, so the write can neither block (a login is far smaller than
                // a pipe buffer) nor raise SIGPIPE. Only the worker inherits the reading end.
                let pipe = Pipe()
                try pipe.fileHandleForWriting.write(contentsOf: login)
                try pipe.fileHandleForWriting.close()
                process.standardInput = pipe
                input = pipe
            }
            try process.run()
            try? input?.fileHandleForReading.close()
            // The process number alone would be trusted again after a restart, or when
            // it is reused: record which process this is.
            identity = SessionIdentity.current(pid: process.processIdentifier)
            if let identity {
                try? identity.fileContent.write(to: dir.appendingPathComponent(SessionIdentity.fileName), atomically: true, encoding: .utf8)
            }
            session = dir; active = p.id
            stopRequested = nil
            workerSignalled = false
            lastFailure = nil
            restored = false
            confirmed = false
            sessionStarted = Date()
            show(SessionStatus(phase: .connecting, message: "Starting in the background…"))
            UserDefaults.standard.set(dir.lastPathComponent, forKey: "session")
        } catch {
            if let work { try? fm.removeItem(at: work) }
            active = nil
            show(.idle)
            if error is ConnectionCancelled {
                // The user closed the question about the login: not a failure.
                log.record(p.name, "Connection cancelled")
            } else {
                fail(p, error.localizedDescription)
            }
        }
    }
    /// The login of a profile for a connect. What is wrong with an unusable one is
    /// remembered in `loginIssues`, so that Edit can say it without reading the item.
    private func savedLogin(_ p: Profile) throws -> VPNLogin {
        let item: BoundLogin?
        do {
            item = try Vault.read(p.id)
        } catch {
            loginIssues[p.id] = .unreadable
            throw Problem("The saved login of this profile could not be read from the Keychain. Connect again and allow access, or open Edit and enter the login again. (" + error.localizedDescription + ")")
        }
        guard let item else {
            loginIssues[p.id] = .missing
            throw Problem("The saved login of this profile is no longer in the Keychain. Open Edit and enter it again.")
        }
        guard item.service == nil else {
            loginIssues[p.id] = .bound
            throw Problem("The login of this profile was saved for a macOS VPN service. Open Edit and click Save to use it with this profile.")
        }
        loginIssues[p.id] = nil
        return item.login
    }

    func stop() {
        if preparation != nil {
            // Nothing was started yet: forget the request.
            preparation = nil
            active = nil
            show(.idle)
            return
        }
        guard let session else { return }
        guard fm.fileExists(atPath: session.path) else {
            // Nothing is left to ask: close the session here.
            reconcile(restoring: false)
            return
        }
        // From here on the disconnect is expected: `press` acts when it does not come.
        if stopRequested == nil { stopRequested = Model.awakeTime }
        do {
            try Data().write(to: session.appendingPathComponent("stop"))
            log.record(activeName, "Disconnect requested")
            show(SessionStatus(phase: .stopping, message: Model.stopRequestedMessage))
        } catch {
            let message = "The disconnect could not be requested. " + error.localizedDescription
            log.record(activeName, message)
            lastFailure = SessionFailure(profile: active, message: message, date: Date())
        }
    }

    /// Asks for the disconnect that must come before the app quits. True when the app
    /// can quit at once. False when it has to wait: the answer then follows through
    /// `NSApp.reply(toApplicationShouldTerminate:)`, when the session has ended or
    /// after `StopPatience.quitAfter` at the latest.
    func requestQuit() -> Bool {
        if preparation != nil { stop() }
        guard session != nil else { return true }
        if quitPending { return false }
        stop()
        guard session != nil else { return true }
        quitPending = true
        quitRequested = Model.awakeTime
        show(SessionStatus(phase: .stopping, message: "Disconnecting before quitting…"))
        return false
    }

    private func answerQuit() {
        quitPending = false
        quitRequested = nil
        NSApp.reply(toApplicationShouldTerminate: true)
    }

    private static let stopRequestedMessage = "Disconnect requested…"
    /// The clock for how long a disconnect has been awaited. It stands still while the
    /// Mac sleeps, as the workers do: a lid closed right after Disconnect must not make
    /// the wait look hours long.
    private static var awakeTime: TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// Closes the session with the last status its worker reported. Whatever that was,
    /// the session ends as disconnected or as failed (`SessionStatus.final`).
    private func end(_ reported: SessionStatus?) {
        let final = SessionStatus.final(reported)
        let name = activeName
        // A stop marker found in a restored session was written by an earlier run of the
        // app (a quit or a logout that did not wait for the end): that end was asked for.
        let askedBeforeLaunch = restored && exists("stop")
        if let session { readEvents(session); try? fm.removeItem(at: session) }
        // The event log of the session normally ends with the same words.
        if log.entries.last(where: { $0.profile == name })?.message != final.message {
            log.record(name, final.message, category: final.phase.rawValue)
        }
        logOffset = 0
        UserDefaults.standard.removeObject(forKey: "session")
        if final.phase == .failed && !askedBeforeLaunch {
            lastFailure = SessionFailure(profile: active, message: final.message, date: Date())
            // What the VPN service noted about this session explains most failures.
            if let sessionStarted { readServiceLog(since: sessionStarted, profile: name) }
        }
        // A disconnect the user asked for is never worth a notification, however it went.
        let asked = stopRequested != nil || quitPending || askedBeforeLaunch
        if let notice = UserNotice.sessionEnded(final, asked: asked, confirmed: confirmed, watching: NSApp.isActive, profile: name) {
            notifier.post(notice)
        }
        session = nil; active = nil
        identity = nil
        stopRequested = nil
        workerSignalled = false
        restored = false
        confirmed = false
        sessionStarted = nil
        show(final)
        // Quitting was only waiting for this. However the session ended, the answer is
        // yes: a logout or a shutdown must not be held back.
        if quitPending { answerQuit() }
    }

    /// Adds to the log what the VPN service wrote since `since`. The file is read away
    /// from the main thread; the service never writes configurations, keys or logins
    /// to it (see AI.md, Diagnostics).
    private func readServiceLog(since: Date, profile: String) {
        Task {
            let lines = await Task.detached { () -> [ServiceLogLine] in
                guard let text = ServiceLogLine.tail() else { return [] }
                return ServiceLogLine.lines(in: text, since: since)
            }.value
            for line in lines {
                log.record(profile, line.message, category: LogBook.service, at: line.date)
            }
        }
    }

    /// Sends a signal to the session worker, after checking that the process with its
    /// number is still the one this app started.
    private func signalWorker(_ signal: Int32) -> Bool {
        guard let identity, identity.state() == .running else { return false }
        return kill(identity.pid, signal) == 0
    }

    /// A disconnect was asked for and has not come. First the worker is told to end
    /// now; if that does not help either, the session is declared over.
    private func press() {
        guard let asked = stopRequested else { return }
        switch StopPatience.step(waited: Model.awakeTime - asked, signalled: workerSignalled) {
        case .wait:
            return
        case .signal:
            workerSignalled = true
            let told = signalWorker(SIGTERM)
            log.record(activeName, told
                ? "The disconnect is taking long: the session worker was told to end now."
                : "The disconnect is taking long, and the session worker cannot be identified.")
        case .abandon:
            _ = signalWorker(SIGKILL)
            log.record(activeName, "The session worker did not end. Its session is removed, which makes the VPN service close the tunnel.")
            end(SessionStatus(phase: .failed, message: "The VPN did not confirm that it disconnected. The VPN service is still closing it."))
        }
    }
    private var activeName: String { profiles.first { $0.id == active }?.name ?? "VPN" }

    private func readEvents(_ directory: URL) {
        guard let file = try? FileHandle(forReadingFrom: directory.appendingPathComponent("events")) else { return }
        defer { try? file.close() }
        do {
            try file.seek(toOffset: logOffset)
            guard let data = try file.read(upToCount: 65536), let newline = data.lastIndex(of: 10) else { return }
            let complete = data[...newline]
            logOffset += UInt64(complete.count)
            for line in String(decoding: complete, as: UTF8.self).split(separator: "\n") {
                if let event = SessionEvent(line: String(line)) {
                    log.record(activeName, event.text, category: event.phase?.rawValue, at: event.date)
                }
            }
        } catch { return }
    }

    private func snapshot() -> SessionSnapshot {
        SessionSnapshot.take(exists: { exists($0) }, read: { content($0) })
    }

    /// What became of a session that has no worker any more, and the line for the log.
    private struct Loss {
        let status: SessionStatus
        let note: String
    }

    /// Looks whether the session lost its worker or its directory. A process number is
    /// not enough to tell: after a restart, or once the number is reused, it belongs to
    /// something else (`SessionIdentity`).
    private func loss(restoring: Bool) -> Loss? {
        guard let session else { return nil }
        let closed = SessionStatus(phase: .disconnected, message: SessionPhase.disconnected.label)
        if !fm.fileExists(atPath: session.path) {
            if restoring {
                return Loss(status: closed, note: "The files of the previous VPN session are gone. The session is closed.")
            }
            return Loss(status: SessionStatus(phase: .failed, message: "The files of this VPN session were removed, so the VPN was disconnected."),
                        note: "The session directory no longer exists.")
        }
        let stopped = SessionStatus(phase: .failed, message: restoring
            ? "The VPN connection ended while VARCO was not running."
            : "The connection stopped unexpectedly.")
        if let identity {
            switch identity.state() {
            case .running:
                return nil
            case .gone(.restarted):
                return Loss(status: closed, note: "The Mac was restarted since this VPN session began. The session is closed.")
            case .gone(.exited):
                return Loss(status: stopped, note: "The session worker (process \(identity.pid)) is gone and left no final status.")
            case .gone(.replaced):
                return Loss(status: stopped, note: "The session worker is gone: process \(identity.pid) is now another program.")
            }
        }
        // A session of a version that recorded only the process number. One that began
        // before this Mac was started cannot have a worker, whoever has the number now.
        if let booted = SystemFacts.bootTime(), let attributes = try? fm.attributesOfItem(atPath: session.path),
           let created = attributes[.creationDate] as? Date, created < booted {
            return Loss(status: closed, note: "The Mac was restarted since this VPN session began. The session is closed.")
        }
        guard let pid = read("pid").flatMap(Int32.init), pid > 1 else { return nil }
        guard kill(pid, 0) != 0 && errno == ESRCH else { return nil }
        return Loss(status: stopped, note: "The session worker (process \(pid)) is gone and left no final status.")
    }

    private func poll() { reconcile(restoring: false) }

    /// Brings the model up to date with the session directory. `restoring` is the
    /// first look at a session that was found when the app started.
    private func reconcile(restoring: Bool) {
        guard let session else { return }
        var seen = snapshot()
        if case .running = seen, let lost = loss(restoring: restoring) {
            // The worker may have finished properly between the two looks.
            seen = snapshot()
            if case .running = seen {
                // The plain sentence is the status; what happened is for the log.
                readEvents(session)
                log.record(activeName, lost.note)
                end(lost.status)
                return
            }
        }
        if case .finished(let final) = seen {
            end(final)
            return
        }
        if identity == nil, read("pid") == nil, let attr = try? fm.attributesOfItem(atPath: session.path),
           let created = attr[.creationDate] as? Date, Date().timeIntervalSince(created) > 90 {
            end(SessionStatus(phase: .failed, message: "The session could not start."))
            return
        }
        readEvents(session)
        if quitPending, let asked = quitRequested, Model.awakeTime - asked >= StopPatience.quitAfter {
            // The quit has waited long enough. The worker is told to end, and the app
            // goes: without its processes the service takes the tunnel down by itself.
            if !workerSignalled {
                workerSignalled = true
                _ = signalWorker(SIGTERM)
            }
            answerQuit()
            return
        }
        if stopRequested != nil || exists("stop") {
            // Asked to stop: what the workers still report no longer matters. The phase
            // is set here for a session whose stop was requested before this app started.
            if stopRequested == nil { stopRequested = Model.awakeTime }
            if phase != .stopping { show(SessionStatus(phase: .stopping, message: Model.stopRequestedMessage)) }
            press()
            return
        }
        if case .running(let reported?) = seen { show(reported) }
    }
}
