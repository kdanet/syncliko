import AppKit
import SynclikoTransport
import UserNotifications

/// Notifications about files. (Clips need none: they are simply there when you paste.)
@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Notifier()
    /// Tests must not put anything on the user's screen.
    private let isEnabled = !AppEnvironment.isUnderTest
    private nonisolated static let received = "received", showInFinder = "showInFinder", paths = "paths"

    /// Called before the app has finished launching: a click on a notification may be what launches it.
    func start() {
        guard isEnabled else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let show = UNNotificationAction(identifier: Self.showInFinder, title: String(localized: "Show in Finder"))
        center.setNotificationCategories([UNNotificationCategory(identifier: Self.received, actions: [show], intentIdentifiers: [])])
    }

    /// macOS asks the user only the first time.
    func askForPermission() {
        guard isEnabled else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    // MARK: Telling

    /// Devices that files wait for, as far as the user was told.
    private var waiting: Set<PairedDevice.ID> = []

    /// Files that arrived or failed.
    func tell(_ items: [FileItem]) {
        for files in Dictionary(grouping: items.filter { $0.problem == nil }, by: \.deviceID).values { post(Self.received(files)) }
        for (problem, files) in Dictionary(grouping: items, by: \.problem) {
            if let problem { post(Self.content(files.map(\.name), problem)) }
        }
    }

    /// Files that can't go before the user does something: turns on the device's screen or resumes syncing.
    func tellWaiting(_ names: [String], _ reason: String, for device: PairedDevice) {
        let content = Self.content(names, reason)
        content.sound = nil
        waiting.insert(device.id)
        post(content, id: Self.waitingID(device.id)) { self.waiting.contains(device.id) }
    }

    /// A file is moving or none is left, so that notification is out of date.
    func stopWaiting(for device: PairedDevice.ID) {
        waiting.remove(device)
        #if DEBUG
        guard isEnabled else { return withdrawn.append(device) }
        #endif
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.waitingID(device)])
    }

    private static func waitingID(_ device: PairedDevice.ID) -> String { "waiting-\(device)" }

    private static func received(_ files: [FileItem]) -> UNMutableNotificationContent {
        let content = content(files.map(\.name), String(localized: "Received from \(files[0].deviceName)"))
        content.categoryIdentifier = received
        content.userInfo = [paths: files.compactMap { $0.url?.path(percentEncoded: false) }]
        return content
    }

    private static func content(_ names: [String], _ body: String) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = names.count == 1 ? names[0] : String(localized: "\(names.count) files")
        content.body = body
        content.sound = .default
        return content
    }

    private func post(_ content: UNMutableNotificationContent, id: String = UUID().uuidString, ifStill isTrue: @escaping @MainActor () -> Bool = { true }) {
        #if DEBUG
        guard isEnabled else {
            log.notice("notification: \(content.title, privacy: .public) | \(content.body, privacy: .public)")
            return skipped.append(content)
        }
        #endif
        let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        Task {
            // This waits for the user's answer if macOS is just asking, and by then the news may be old.
            guard (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) == true, isTrue() else { return }
            try? await UNUserNotificationCenter.current().add(request)
        }
    }

    #if DEBUG
    /// What a test run would have shown.
    private(set) var skipped: [UNMutableNotificationContent] = []
    /// The devices whose "Waiting for…" it would have taken back.
    private(set) var withdrawn: [PairedDevice.ID] = []
    #endif

    // MARK: Clicks

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler done: @escaping () -> Void) {
        let paths = response.notification.request.content.userInfo[Self.paths] as? [String] ?? [], action = response.actionIdentifier
        DispatchQueue.main.async { MainActor.assumeIsolated { self.clicked(action, on: paths.map { URL(fileURLWithPath: $0) }) } }
        done()
    }

    /// Also while a window of Syncliko is in front.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler present: @escaping (UNNotificationPresentationOptions) -> Void) {
        present([.banner, .list, .sound])
    }

    private func clicked(_ action: String, on files: [URL]) {
        AppDelegate.calledFromOutside()
        // In the background: their disk may be asleep.
        DispatchQueue.global(qos: .userInitiated).async {
            let there = files.filter { !LocalFiles.isGone($0) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if there.isEmpty {
                        // Waiting, failed, moved or deleted: the list says more and has the buttons.
                        WindowPresenter.shared.showSettings(.recent)
                    } else if files.count == 1, action != Self.showInFinder {
                        NSWorkspace.shared.open(there[0])
                    } else {
                        NSWorkspace.shared.activateFileViewerSelecting(there)
                    }
                }
            }
        }
    }
}
