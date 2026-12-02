import AppKit
@preconcurrency import UserNotifications

/// Posts the notices of Sources/UserNotice.swift to Notification Centre. Everything
/// here degrades silently: without permission, or in a process that is not the app
/// bundle, nothing is posted and nothing is reported.
@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    /// Called when the user clicks a notification of VARCO.
    var opened: (() -> Void)?
    private var asked = false

    /// Notification Centre works only for an app bundle; asking for it from a bare
    /// executable, such as a test, raises an exception.
    private let center: UNUserNotificationCenter? = {
        guard Bundle.main.bundleIdentifier != nil, Bundle.main.bundleURL.pathExtension == "app" else { return nil }
        return UNUserNotificationCenter.current()
    }()

    override init() {
        super.init()
        // Before the app has finished launching, so that a click on a notification
        // that started the app arrives here.
        center?.delegate = self
    }

    /// Asks for the permission to notify, once per run and only while the user has not
    /// decided. Call it the first time a notification could become relevant.
    func prepare() {
        guard !asked, let center else { return }
        asked = true
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .notDetermined else { return }
            center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
    }

    func post(_ notice: UserNotice) {
        guard let center else { return }
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else { return }
            let content = UNMutableNotificationContent()
            content.title = notice.title
            content.body = notice.body
            content.sound = .default
            center.add(UNNotificationRequest(identifier: notice.identifier, content: content, trigger: nil)) { _ in }
        }
    }

    // A notice was decided on knowing whether VARCO is in front (UserNotice), so it is
    // shown there too.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        Task { @MainActor in self.opened?() }
        completionHandler()
    }
}
