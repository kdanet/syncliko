import AppKit

/// The ways to pick files for a device: "Send Files…", the service in Finder and a drop on the menu bar icon.
@MainActor
final class FileSender: NSObject {
    static let shared = FileSender()
    private weak var model: AppModel?
    private weak var panel: NSOpenPanel?
    /// Waits for the user to pick a device in the menu.
    private var unaddressed: [URL] = []

    func attach(_ model: AppModel) { self.model = model }

    var canSend: Bool { model?.devices.isEmpty == false }

    // MARK: Open panel

    func chooseFiles() {
        guard let targets = model?.fileTargets, let first = targets.first?.device else { return }
        NSApp.activate()
        if let panel { return panel.makeKeyAndOrderFront(nil) }
        let panel = NSOpenPanel(), popup = targets.count > 1 ? Self.popup(targets) : nil
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = String(localized: "Send")
        if let popup {
            panel.message = String(localized: "Choose files or folders to send")
            panel.accessoryView = Self.accessory(popup)
            panel.isAccessoryViewDisclosed = true // or it hides behind an Options button
        } else {
            panel.message = String(localized: "Choose files or folders to send to \(first.name)")
        }
        self.panel = panel
        // Not runModal(): that would hold up the main queue, and with it all syncing, for as long as the panel is open.
        panel.begin { [weak self] response in
            self?.panel = nil // it can't be shown again, even if macOS keeps it
            if response == .OK { self?.send(panel.urls, to: popup?.selectedItem?.representedObject as? Device ?? first) }
        }
    }

    static func popup(_ targets: [DeviceState]) -> NSPopUpButton {
        let popup = NSPopUpButton()
        for item in items(targets) { popup.menu?.addItem(item) }
        popup.selectItem(at: 0)
        return popup
    }

    static func accessory(_ popup: NSPopUpButton) -> NSView {
        let row = NSStackView(views: [NSTextField(labelWithString: String(localized: "To:")), popup])
        row.edgeInsets = NSEdgeInsets(top: 12, left: 20, bottom: 12, right: 20)
        return row
    }

    // MARK: Finder

    /// "Send with Syncliko" in Finder's context menu. The method's name is in Info.plist.
    @objc func sendFiles(_ pasteboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        AppDelegate.calledFromOutside()
        send(Self.files(on: pasteboard))
    }

    static func files(on pasteboard: NSPasteboard) -> [URL] {
        pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }

    /// Sends to the only device or asks which one.
    func send(_ urls: [URL]) {
        guard let model, !urls.isEmpty else { return }
        let targets = model.fileTargets
        switch targets.count {
        // Finder has just launched Syncliko, and the network needs a moment to say who is in it.
        case 0 where !model.network.isKnown:
            Task {
                await model.network.waitUntilKnown()
                send(urls)
            }
        case 0:
            model.beginPairing()
            WindowPresenter.shared.showPairing()
        case 1:
            send(urls, to: targets[0].device)
        default:
            unaddressed = urls
            // Not from a main queue block: nothing else on that queue, syncing included, would run while the menu is open. And not
            // right here, because Finder and the drag wait for us.
            RunLoop.main.perform { MainActor.assumeIsolated { self.showMenu() } }
        }
    }

    private func showMenu() {
        guard let targets = model?.fileTargets else { return }
        Self.menu(targets, for: unaddressed, target: self, action: #selector(pick)).popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    static func menu(_ targets: [DeviceState], for urls: [URL], target: AnyObject?, action: Selector?) -> NSMenu {
        let menu = NSMenu()
        menu.addItem(.sectionHeader(title: urls.count == 1
            ? String(localized: "Send “\(urls[0].lastPathComponent)” to")
            : String(localized: "Send \(urls.count) files to")))
        for item in items(targets) {
            item.target = target
            item.action = action
            menu.addItem(item)
        }
        return menu
    }

    @objc private func pick(_ item: NSMenuItem) {
        if let device = item.representedObject as? Device { send(unaddressed, to: device) }
    }

    private static func items(_ targets: [DeviceState]) -> [NSMenuItem] {
        targets.map { target in
            let item = NSMenuItem(title: target.device.name, action: nil, keyEquivalent: "")
            item.subtitle = target.summary
            item.representedObject = target.device
            return item
        }
    }

    // MARK: Sending

    private func send(_ urls: [URL], to device: Device) {
        guard let model, model.devices.contains(where: { $0.id == device.id }) else { return }
        let ids = Set(model.files.send(urls, to: device))
        Task {
            // Not at once: when a click in Finder has just launched Syncliko, the phone needs a moment to connect.
            try? await Task.sleep(for: .seconds(3))
            let state = model.fileTargets.first { $0.id == device.id }
            let held = model.files.unfinished.filter { ids.contains($0.id) && $0.holdup(device: state, isPaused: model.isPaused) != nil }
            guard let reason = held.first?.holdup(device: state, isPaused: model.isPaused) else { return }
            Notifier.shared.tellWaiting(held.map(\.name), reason, for: device)
        }
    }
}

extension AppModel {
    /// Where files can go: the device that got the last ones first, then connected ones.
    var fileTargets: [DeviceState] {
        let states = deviceStates
        return states.filter { $0.id == files.lastDevice } + states.filter { $0.id != files.lastDevice }
    }
}
