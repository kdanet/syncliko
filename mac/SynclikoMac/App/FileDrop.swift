import AppKit

/// Sends files dropped on the menu bar icon. MenuBarExtra has no API for that, but its window asks its delegate about drags.
/// If a future macOS does this differently, drops stop working and nothing else does.
@MainActor
final class FileDrop: NSObject, NSWindowDelegate {
    static let shared = FileDrop()
    private var observer: (any NSObjectProtocol)?

    /// Every display with a menu bar has a window of its own. They come up after launch, with a new display and when the icon is
    /// shown again after it was hidden; each time they land on a screen.
    func start() {
        NSApp.windows.forEach(attach)
        observer = NotificationCenter.default.addObserver(forName: NSWindow.didChangeScreenNotification, object: nil, queue: .main) { [weak self] notification in
            let window = notification.object as? NSWindow
            MainActor.assumeIsolated { if let window { self?.attach(window) } }
        }
    }

    private func attach(_ window: NSWindow) {
        guard Self.isStatusBar(window), window.delegate == nil else { return }
        window.delegate = self
        window.registerForDraggedTypes([.fileURL])
    }

    static func isStatusBar(_ window: NSWindow) -> Bool { window.className == "NSStatusBarWindow" }

    @objc func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        FileSender.shared.canSend && sender.draggingSourceOperationMask.contains(.copy) ? .copy : []
    }

    @objc func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let files = FileSender.files(on: sender.draggingPasteboard)
        // Later: the drag goes on until this returns.
        RunLoop.main.perform { MainActor.assumeIsolated { FileSender.shared.send(files) } }
        return !files.isEmpty
    }
}
