import AppKit
import SynclikoProtocol
import UserNotifications

/// Notifications about files, and about what devices do that the user should know or decide. (Clips need none: they are simply there when you paste.)
@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Notifier()
    /// Tests must not put anything on the user's screen.
    private let isEnabled = !AppEnvironment.isUnderTest
    private nonisolated static let received = "received", showInFinder = "showInFinder", paths = "paths"
    /// The other kinds of notifications, their buttons, and whom or what they are about.
    private nonisolated static let devices = "devices", offer = "offer", clipRequest = "clipRequest", fileRequest = "fileRequest", yes = "yes", no = "no", subject = "subject"
    private weak var model: AppModel?

    func attach(_ model: AppModel) { self.model = model }

    /// Called before the app has finished launching: a click on a notification may be what launches it.
    func start() {
        guard isEnabled else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let show = UNNotificationAction(identifier: Self.showInFinder, title: String(localized: "Show in Finder"))
        func action(_ id: String, _ title: String.LocalizationValue) -> UNNotificationAction { UNNotificationAction(identifier: id, title: String(localized: title)) }
        center.setNotificationCategories([
            UNNotificationCategory(identifier: Self.received, actions: [show], intentIdentifiers: []),
            UNNotificationCategory(identifier: Self.devices, actions: [], intentIdentifiers: []),
            UNNotificationCategory(identifier: Self.offer, actions: [action(Self.yes, "Copy")], intentIdentifiers: []),
            UNNotificationCategory(identifier: Self.clipRequest, actions: [action(Self.yes, "Give Once"), action(Self.no, "Don’t Give")], intentIdentifiers: []),
            UNNotificationCategory(identifier: Self.fileRequest, actions: [action(Self.yes, "Accept"), action(Self.no, "Decline")], intentIdentifiers: []),
        ])
    }

    /// macOS asks the user only the first time.
    func askForPermission() {
        guard isEnabled else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    // MARK: Telling

    /// Devices that files wait for, as far as the user was told.
    private var waiting: Set<Device.ID> = []

    /// Files that arrived or failed.
    func tell(_ items: [FileItem]) {
        for files in Dictionary(grouping: items.filter { $0.problem == nil }, by: \.deviceID).values { post(Self.received(files)) }
        for (problem, files) in Dictionary(grouping: items, by: \.problem) {
            if let problem { post(Self.content(files.map(\.name), problem)) }
        }
    }

    /// Somebody changed who shares the clipboard.
    func tellDevices(_ title: String, _ message: String) { post(Self.content([title], message, Self.devices)) }

    /// A server copied something. It isn't put on the clipboard: a command there shouldn't end up in a terminal here unnoticed.
    func tellOffer(_ clip: Clip, from name: String) {
        // The latest one only: a server could copy something every second.
        post(Self.content([String(localized: "Copied on \(name)")], Self.preview(clip), Self.offer, about: clip.id), id: "offer-\(name)")
    }

    static func preview(_ clip: Clip) -> String {
        if clip.header.sensitive { return String(localized: "Password or code") }
        guard clip.kind != .image else { return String(localized: "Image") }
        return String((clip.text ?? "").prefix(200))
    }

    func tellRequest(_ id: Device.ID, _ name: String) {
        post(Self.content([Self.asks(name)], Self.gets(isSecret: model?.isLastCopySecret == true), Self.clipRequest, about: id), id: Self.requestID(id))
    }

    static func gets(isSecret: Bool) -> String {
        isSecret ? String(localized: "It gets what you copied last: a password or code.") : String(localized: "It gets what you copied last.")
    }

    static func asks(_ name: String) -> String { String(localized: "\(name) asks for the clipboard") }

    func tellFileRequest(_ item: FileItem) {
        post(Self.content([item.name], String(localized: "\(item.deviceName) wants to send this file"), Self.fileRequest, about: item.id), id: Self.requestID(item.id))
    }

    /// It has been answered, or nobody waits for it any more.
    func withdrawRequest(_ id: String) {
        guard isEnabled else { return }
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.requestID(id)])
    }

    private static func requestID(_ id: String) -> String { "request-\(id)" }

    private static func content(_ names: [String], _ body: String, _ category: String, about id: String = "") -> UNMutableNotificationContent {
        let content = content(names, body)
        (content.categoryIdentifier, content.userInfo) = (category, [subject: id])
        return content
    }

    /// Files that can't go before the user does something: turns on the device's screen or resumes syncing.
    func tellWaiting(_ names: [String], _ reason: String, for device: Device) {
        let content = Self.content(names, reason)
        content.sound = nil
        waiting.insert(device.id)
        post(content, id: Self.waitingID(device.id)) { self.waiting.contains(device.id) }
    }

    /// A file is moving or none is left, so that notification is out of date.
    func stopWaiting(for device: Device.ID) {
        waiting.remove(device)
        #if DEBUG
        guard isEnabled else { return withdrawn.append(device) }
        #endif
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.waitingID(device)])
    }

    private static func waitingID(_ device: Device.ID) -> String { "waiting-\(device)" }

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
    private(set) var withdrawn: [Device.ID] = []
    #endif

    // MARK: Clicks

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler done: @escaping () -> Void) {
        let content = response.notification.request.content, category = content.categoryIdentifier, action = response.actionIdentifier
        let paths = content.userInfo[Self.paths] as? [String] ?? [], subject = content.userInfo[Self.subject] as? String
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                if let subject { self.clicked(action, category, subject) } else { self.clicked(action, on: paths.map { URL(fileURLWithPath: $0) }) }
            }
        }
        done()
    }

    /// Also while a window of Syncliko is in front.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler present: @escaping (UNNotificationPresentationOptions) -> Void) {
        present([.banner, .list, .sound])
    }

    private func clicked(_ action: String, _ category: String, _ subject: String) {
        AppDelegate.calledFromOutside()
        let isYes = action == Self.yes, isAnswer = isYes || action == Self.no
        switch category {
        case Self.offer: if let offer = model?.network.offers.first(where: { $0.id == subject }) { model?.take(offer) }
        case Self.clipRequest where isAnswer:
            guard let request = model?.network.requests.first(where: { $0.id == subject }) else { return }
            if isYes { model?.give(request) } else { model?.network.refuse(request.id) }
        case Self.fileRequest where isAnswer:
            guard let item = model?.files.item(subject), item.state == .asking else { return }
            if isYes { model?.files.accept(item) } else { model?.files.cancel([item]) }
        case Self.fileRequest: WindowPresenter.shared.showSettings(.recent)
        default: WindowPresenter.shared.showSettings(.devices)
        }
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
