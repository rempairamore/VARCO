import AppKit
import SwiftUI
import Combine

@MainActor
func runVARCO() {
    let app = NSApplication.shared
    let controller = StatusBar()
    app.setActivationPolicy(.accessory)
    app.delegate = controller
    withExtendedLifetime(controller) { app.run() }
}

@MainActor
final class StatusBar: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let model = Model()
    private var item: NSStatusItem?
    private let panel = NSPopover()
    private var window: NSWindow?
    /// What the profiles window shows: a profile, a settings pane or the log.
    private let route = WindowRoute()
    private var outsideClicks: Any?
    private var listener: AnyCancellable?
    /// Follows the appearance chosen under General.
    private var appearanceChoice: AnyCancellable?
    private var motion: Task<Void, Never>?
    /// Redraws the connected glyph, which keeps its colour, when the menu bar turns
    /// light or dark (MenuBarArt).
    private var appearanceWatch: NSKeyValueObservation?
    /// What the status item shows now.
    private var drawn: MenuBarGlyph?
    /// macOS announced a logout, a restart or a shutdown.
    private var poweringOff = false
    private var powerOff: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item = status
        status.button?.image = MenuBarArt.idle
        appearanceWatch = status.button?.observe(\.effectiveAppearance) { button, _ in
            Task { @MainActor in button.needsDisplay = true }
        }
        status.button?.target = self
        status.button?.action = #selector(togglePanel)
        panel.behavior = .transient
        panel.delegate = self
        let tray = NSHostingController(rootView: Tray(manage: { [weak self] in self?.showProfiles() }, showLogs: { [weak self] in self?.showLogs() }).environmentObject(model))
        // The popover is as tall as its content, which changes: a failure line, the
        // connection time, more or fewer profiles.
        tray.sizingOptions = [.preferredContentSize]
        panel.contentViewController = tray
        // The choice is applied at once, also while the window or the popover is open.
        appearanceChoice = UserDefaults.standard.publisher(for: \.appearance)
            .sink { [weak self] _ in Task { @MainActor in self?.applyAppearance() } }
        // The status item shows the session, never the text of a status: MenuBarState
        // (Sources/SessionStatus.swift) derives from the phase and the last failure.
        listener = model.$active.combineLatest(model.$status, model.$lastFailure, model.$profiles)
            .map { active, status, failure, profiles -> MenuBarState in
                func name(_ id: UUID?) -> String? { profiles.first { $0.id == id }?.name }
                return MenuBarState(active: active, phase: status.phase, profile: name(active),
                                    failure: failure, failedProfile: name(failure?.profile))
            }
            .removeDuplicates()
            .sink { [weak self] state in self?.render(state) }
        model.notifier.opened = { [weak self] in self?.showProfiles() }
        // A logout, a restart or a shutdown must never meet a question (see
        // applicationShouldTerminate).
        powerOff = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.poweringOff = true }
        }
        NSApp.mainMenu = mainMenu()
        // The window opens by itself only when there is something to do in it: no
        // profile yet, or something to say about the profile list. Otherwise VARCO
        // starts as a menu bar item, which is what starting at login needs.
        if model.profiles.isEmpty || !model.notice.isEmpty { showProfiles() }
    }

    /// The menu bar of an app without a Dock icon is never shown, but its key
    /// equivalents work: without these items ⌘Z, ⌘C, ⌘W and the like reach nothing.
    private func mainMenu() -> NSMenu {
        let menu = NSMenu()
        let appMenu = NSMenuItem()
        menu.addItem(appMenu)
        let actions = NSMenu()
        actions.addItem(withTitle: "Quit VARCO", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenu.submenu = actions
        let fileItem = NSMenuItem()
        menu.addItem(fileItem)
        let file = NSMenu(title: "File")
        file.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileItem.submenu = file
        let editItem = NSMenuItem()
        menu.addItem(editItem)
        let edit = NSMenu(title: "Edit")
        // Undo and Redo serve the text fields and the configuration editor, whose text
        // view keeps an undo stack.
        for (title, action, key) in [("Undo","undo:","z"),("Redo","redo:","Z"),("Cut","cut:","x"),("Copy","copy:","c"),("Paste","paste:","v"),("Select all","selectAll:","a")] {
            edit.addItem(withTitle: title, action: NSSelectorFromString(action), keyEquivalent: key)
        }
        // The find bar of a text view (NSTextFinder).
        let find = edit.addItem(withTitle: "Find…", action: #selector(NSResponder.performTextFinderAction(_:)), keyEquivalent: "f")
        find.tag = NSTextFinder.Action.showFindInterface.rawValue
        editItem.submenu = edit
        let windowItem = NSMenuItem()
        menu.addItem(windowItem)
        let windows = NSMenu(title: "Window")
        windows.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowItem.submenu = windows
        return menu
    }

    /// Draws the state of the session with the Tunnel glyph (MenuBarArt): the two
    /// arches (idle), the inner arch dashed and moving (in progress), the inner arch
    /// filled with light (connected), the arches with a badge (the last session failed).
    /// The tooltip and the accessibility label say the same in words.
    private func render(_ state: MenuBarState) {
        guard let button = item?.button else { return }
        button.toolTip = state.title
        button.setAccessibilityLabel(state.title)
        // Only the words changed (another phase of a connect, a renamed profile): the
        // picture, and a movement that is under way, stay as they are.
        if state.glyph == drawn { return }
        let before = drawn
        drawn = state.glyph
        motion?.cancel()
        motion = nil
        let still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        switch state.glyph {
        case .idle:
            button.image = MenuBarArt.idle
        case .failed:
            button.image = MenuBarArt.failed
        case .working:
            if still {
                button.image = MenuBarArt.workingStill
                return
            }
            motion = Task { @MainActor in
                while !Task.isCancelled {
                    for frame in MenuBarArt.working {
                        guard !Task.isCancelled else { return }
                        button.image = frame
                        try? await Task.sleep(nanoseconds: MenuBarArt.workingStep)
                    }
                }
            }
        case .connected:
            // The light rises once, when the tunnel is confirmed. At launch, with a
            // session that is already connected, it is simply there.
            if still || before == nil {
                button.image = MenuBarArt.connected
                return
            }
            motion = Task { @MainActor in
                for frame in MenuBarArt.connecting {
                    guard !Task.isCancelled else { return }
                    button.image = frame
                    try? await Task.sleep(nanoseconds: MenuBarArt.connectingStep)
                }
            }
        }
    }

    @objc private func togglePanel() {
        guard let button = item?.button else { return }
        if panel.isShown { panel.performClose(nil) }
        else {
            // The popover is a window like the others: it takes the keyboard, and its
            // tooltips appear only in the active app.
            NSApp.activate(ignoringOtherApps: true)
            model.updateAvailability()
            panel.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            panel.contentViewController?.view.window?.makeKey()
        }
    }
    func popoverDidShow(_ notification: Notification) {
        if let outsideClicks { NSEvent.removeMonitor(outsideClicks) }
        outsideClicks = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
            self?.panel.performClose(nil)
        }
    }
    func popoverDidClose(_ notification: Notification) {
        if let outsideClicks { NSEvent.removeMonitor(outsideClicks); self.outsideClicks = nil }
    }
    func applicationDidResignActive(_ notification: Notification) {
        // Only the popover is transient. The windows stay where they are, at the
        // normal level, like the windows of any other app.
        if panel.isShown { panel.performClose(nil) }
    }

    /// The profiles window: a sidebar that reaches the top of the window, like System
    /// Settings, and a title bar that shows the pane under it (in the dark appearance,
    /// Dracula's background) instead of a band of its own. Its title is the name of the
    /// pane (WindowTitle). It remembers its frame from one run to the next.
    private func makeWindow<Content: View>(_ content: Content) -> NSWindow {
        let w = NSWindow(contentViewController: NSHostingController(rootView: content))
        w.title = "VARCO"
        w.styleMask = [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView]
        w.titlebarAppearsTransparent = true
        w.appearance = AppearanceChoice.current.appearance
        w.isReleasedWhenClosed = false
        w.hidesOnDeactivate = false
        w.setContentSize(NSSize(width: 900, height: 600))
        w.center()
        // The frame of the last run, when there is one; from now on it is saved. The
        // name is new with the sidebar, so the smaller frame of the old window is not used.
        w.setFrameUsingName("VARCO.window")
        w.setFrameAutosaveName("VARCO.window")
        return w
    }

    /// The appearance chosen under General, for the window and the popover; nil follows macOS.
    private func applyAppearance() {
        let chosen = AppearanceChoice.current.appearance
        panel.appearance = chosen
        window?.appearance = chosen
    }

    /// Brings a window of VARCO to the front. Opening a window is the one reason to
    /// activate the app.
    private func present(_ window: NSWindow?) {
        panel.performClose(nil)
        NSApp.activate(ignoringOtherApps: true)
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        window?.makeKeyAndOrderFront(nil)
    }

    /// The log is a pane of the profiles window.
    private func showLogs() { showProfiles(.logs) }

    private func showProfiles(_ pane: WindowPane? = nil) {
        if window == nil {
            window = makeWindow(Dashboard(route: route).environmentObject(model).frame(minWidth: 760, minHeight: 480))
        }
        if let pane { route.pane = pane }
        model.updateAvailability()
        present(window)
    }

    /// Asks before a quit takes the VPN down. True when the user confirms.
    private func confirmQuit() -> Bool {
        let name = model.profiles.first { $0.id == model.active }?.name
        let question = NSAlert()
        question.messageText = name.map { "Disconnect “" + $0 + "” and quit VARCO?" } ?? "Disconnect the VPN and quit VARCO?"
        question.informativeText = "Quitting VARCO closes the VPN connection."
        question.addButton(withTitle: "Disconnect and Quit")
        question.addButton(withTitle: "Cancel")
        panel.performClose(nil)
        NSApp.activate(ignoringOtherApps: true)
        return question.runModal() == .alertFirstButtonReturn
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // A quit the user asks for in person (⌘Q, the Quit button) arrives without an
        // Apple event. A logout, a restart or a shutdown arrives as one, and so does a
        // quit another program asks for: those are never questioned and never
        // cancelled, because .terminateCancel cancels the whole logout.
        let inPerson = NSAppleEventManager.shared().currentAppleEvent == nil && !poweringOff
        if QuitConfirmation.needed(door: model.door, phase: model.phase, inPerson: inPerson), !confirmQuit() {
            return .terminateCancel
        }
        // The model answers later, within seconds.
        return model.requestQuit() ? .terminateNow : .terminateLater
    }
    func applicationWillTerminate(_ notification: Notification) { model.doors.stopAll() }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showProfiles()
        return false
    }
}
