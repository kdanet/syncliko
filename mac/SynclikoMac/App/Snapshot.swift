#if DEBUG
import AppKit
import SwiftUI
import SynclikoProtocol
import SynclikoTransport

/// Debug builds only: renders every screen to PNG on made-up data and quits, for reviewing the UI
/// without real devices or real clipboard history:
///   Syncliko.app/Contents/MacOS/Syncliko -SynclikoSnapshot /tmp/shots [-AppleLanguages '(en)']
/// The preview model never starts the server, reads the Keychain or writes settings.
@MainActor
enum Snapshot {
    nonisolated static var directory: String? { UserDefaults.standard.string(forKey: "SynclikoSnapshot") }

    static func makeModel() -> AppModel { AppModel(preview: [], history: []) }

    static func run(_ model: AppModel) {
        guard let directory else { return }
        let dir = URL(fileURLWithPath: directory, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let fold = PairedDevice(fingerprint: Data(repeating: 0xA1, count: 32), deviceId: "android-fold", name: "Galaxy Z Fold 8",
                                platform: .android, pairedAt: Date(timeIntervalSinceNow: -12 * 86_400))
        let tablet = PairedDevice(fingerprint: Data(repeating: 0xB2, count: 32), deviceId: "android-tab", name: "Galaxy Tab S11",
                                  platform: .android, pairedAt: Date(timeIntervalSinceNow: -40 * 86_400))
        let history = [
            HistoryItem(clip: .text("https://table.io/r/8KX2-Q4", origin: "android"), direction: .received, peerName: fold.name, date: Date(timeIntervalSinceNow: -25)),
            HistoryItem(clip: .text("Pokrovka St 17, Moscow", origin: "mac"), direction: .sent, peerName: fold.name, date: Date(timeIntervalSinceNow: -6 * 60)),
            HistoryItem(clip: Clip.make(kind: .image, mime: "image/png", content: sampleImage(), origin: "android"), direction: .received, peerName: fold.name, date: Date(timeIntervalSinceNow: -50 * 60)),
            HistoryItem(clip: .text("hunter2-correct-horse", origin: "mac", sensitive: true), direction: .sent, peerName: fold.name, date: Date(timeIntervalSinceNow: -2 * 3600)),
            HistoryItem(clip: .text("Booking for Friday: table for 4 at 20:00, the café upstairs. Bring the flowers.", origin: "mac"), direction: .sent, peerName: fold.name, date: Date(timeIntervalSinceNow: -3 * 3600)),
            HistoryItem(clip: .text("Danil Example\n+1 555 0100", origin: "mac"), direction: .sent, peerName: fold.name, date: Date(timeIntervalSinceNow: -26 * 3600), pinned: true),
        ]
        let candidate = PairingCandidate(id: UUID(), request: PairRequest(token: "", deviceId: "android-new", deviceName: "Pixel 11", platform: .android),
                                         fingerprint: Data(repeating: 0xD4, count: 32), code: "482 913")
        let invite = PairingInvite(deviceId: "mac-preview", deviceName: "MacBook Pro", fingerprint: Data(repeating: 0xC3, count: 32),
                                   token: Data(repeating: 0x5A, count: 16), port: Int(SynclikoProtocol.defaultPort),
                                   hosts: ["192.168.1.20", "100.101.102.103"])

        checkRecentRules(model, history)

        for dark in [true, false] {
            let suffix = dark ? "dark" : "light"
            model.setPreview(devices: [fold, tablet], history: history, pairing: .some(nil))
            model.previewOnline = [fold.fingerprintHex]
            render(MenuView(), model, "menu-connected-\(suffix)", dark: dark)
            // ⌘1 is the pinned clip, ⌘2 the newest one; a click copies the row under the pointer. Both show the check mark.
            render(MenuView(), model, "menu-shortcut-\(suffix)", dark: dark) { window in
                press("2", in: window)
                expectCopied(history[0], "⌘2")
                press("1", in: window)
                expectCopied(history[5], "⌘1")
            }
            render(MenuView(), model, "menu-click-\(suffix)", dark: dark) { window in
                click(CGPoint(x: 150, y: 303), in: window)
                expectCopied(history[1], "a click on the third row")
            }
            render(MenuView(), model, "menu-search-return-\(suffix)", dark: dark) { window in
                press("f", in: window)
                for _ in 0..<5 where !(window.firstResponder is NSTextView) { settle() }
                (window.firstResponder as? NSTextView)?.insertText("table", replacementRange: NSRange(location: 0, length: 0))
                settle()
                key(NSDownArrowFunctionKey, code: 125, in: window)
                settle()
                key(NSCarriageReturnCharacter, code: 36, in: window)
                expectCopied(history[4], "Return on the second result")
            }
            render(MenuView(), model, "menu-hover-\(suffix)", dark: dark) { movePointer(to: CGPoint(x: 150, y: 261), in: $0) }
            render(RecentSettings(), model, "settings-recent-hover-\(suffix)", dark: dark, size: CGSize(width: 500, height: 420)) {
                movePointer(to: CGPoint(x: 150, y: 252), in: $0)
            }
            render(MenuView(), model, "menu-search-\(suffix)", dark: dark) { window in
                press("f", in: window)
                for _ in 0..<5 where !(window.firstResponder is NSTextView) { settle() }
                (window.firstResponder as? NSTextView)?.insertText("table", replacementRange: NSRange(location: 0, length: 0))
                settle()
                key(NSDownArrowFunctionKey, code: 125, in: window)
            }
            model.previewOnline = []
            model.setPreview(devices: [fold], history: [])
            render(MenuView(), model, "menu-asleep-\(suffix)", dark: dark)
            model.setPreview(devices: [], history: [])
            render(MenuView(), model, "menu-new-\(suffix)", dark: dark)
            model.setPreview(devices: [fold], history: Array(history.prefix(2)))
            model.previewOnline = [fold.fingerprintHex]
            model.updates.setPreview(.init(version: "0.4.0", page: UpdateChecker.releasesPage, download: nil))
            render(MenuView(), model, "menu-update-\(suffix)", dark: dark)
            model.updates.setPreview(nil, checked: Date(timeIntervalSinceNow: -3 * 3600))
            model.setPreview(history: [], candidate: .some(candidate), access: .default, removed: history)
            render(MenuView(), model, "menu-attention-\(suffix)", dark: dark)
            render(PairingView(), model, "pairing-confirm-\(suffix)", dark: dark)
            model.setPreview(candidate: .some(nil), outcome: .some(.failed), access: .alwaysAllow, removed: [])
            render(PairingView(), model, "pairing-failed-\(suffix)", dark: dark)

            model.setPreview(devices: [fold, tablet], history: history)
            model.previewOnline = [fold.fingerprintHex]
            let settings = CGSize(width: 500, height: 420)
            render(GeneralSettings(), model, "settings-general-\(suffix)", dark: dark, size: settings)
            render(RecentSettings(), model, "settings-recent-\(suffix)", dark: dark, size: settings)
            render(DevicesSettings(), model, "settings-devices-\(suffix)", dark: dark, size: settings)
            render(AboutSettings(), model, "settings-about-\(suffix)", dark: dark, size: settings)
            // Lowering the limit offers an undo that restores the clips and the limit; the check runs on every render.
            model.historyLimit = 0
            render(GeneralSettings(), model, "settings-limit-\(suffix)", dark: dark, size: settings)
            model.undoRemoval()
            precondition(model.historyLimit == 30 && model.history == history.sorted { $0.date > $1.date }, "undo of a lower limit")
            model.setPreview(pairing: .some(PairingSession(invite: invite, expiresAt: Date(timeIntervalSinceNow: 272))))
            render(PairingView(), model, "pairing-\(suffix)", dark: dark)
        }
        exit(0)
    }

    // MARK: Rules of Recent

    private static func check(_ passed: Bool, _ rule: String) { print("\(passed ? "ok  " : "FAIL") \(rule)") }

    private static func checkRecentRules(_ model: AppModel, _ clips: [HistoryItem]) {
        let byDate = clips.sorted { $0.date > $1.date }
        let pinned = clips.first { $0.pinned }!, plain = byDate.first { !$0.pinned }!
        func reset() { model.setPreview(history: byDate, removed: []); model.historyLimit = 30 }

        reset()
        model.clearHistory()
        check(model.history == [pinned], "Clear keeps pinned clips")
        model.undoRemoval()
        check(model.history == byDate, "Undo after Clear brings everything back in order")

        reset()
        model.delete(plain)
        let again = HistoryItem(clip: .text(plain.clip.text ?? "", origin: "mac"), direction: .sent, peerName: nil, date: Date())
        model.setPreview(history: [again] + model.history)
        model.undoRemoval()
        check(model.history.filter { $0.clip.header.sha256 == plain.clip.header.sha256 }.count == 1, "Undo doesn't duplicate a clip that was copied again")

        reset()
        model.historyLimit = 0
        check(model.history == [pinned], "a limit of nothing keeps pinned clips")
        model.setPreview(removed: [])
        model.togglePin(pinned)
        check(model.history.isEmpty && model.removedClips == [pinned], "unpinning past the limit can be undone")
        model.undoRemoval()
        check(model.history == [pinned], "and Undo pins it again")

        reset()
        model.delete(pinned)
        model.delete(plain)
        model.undoRemoval()
        check(model.history.contains(plain) && !model.history.contains(pinned), "Undo is for the latest removal")
        reset()
    }

    // MARK: Interaction

    private static func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.4)) }

    private static func press(_ key: String, in window: NSWindow) {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window.windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key,
                                           isARepeat: false, keyCode: 0) else { return }
        _ = window.performKeyEquivalent(with: event)
    }

    private static func key(_ character: Int, code: UInt16, in window: NSWindow) {
        let characters = String(UnicodeScalar(character)!)
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters,
                                           isARepeat: false, keyCode: code) else { return }
        window.sendEvent(event)
    }

    /// `point` is measured from the top left corner of the window.
    private static func click(_ point: CGPoint, in window: NSWindow) {
        let height = window.contentView?.bounds.height ?? 0
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: CGPoint(x: point.x, y: height - point.y), modifierFlags: [],
                                                 timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                                 eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0) else { return }
            window.sendEvent(event)
        }
    }

    /// What AppKit sends when the pointer enters the window and moves in it.
    private static func movePointer(to point: CGPoint, in window: NSWindow) {
        guard let view = window.contentView else { return }
        window.acceptsMouseMovedEvents = true
        func trackers(_ view: NSView) -> [(NSView, NSTrackingArea)] { view.trackingAreas.map { (view, $0) } + view.subviews.flatMap(trackers) }
        let location = CGPoint(x: point.x, y: view.bounds.height - point.y)
        for (_, area) in trackers(view) {
            guard let owner = area.owner as? NSResponder,
                  let entered = NSEvent.enterExitEvent(with: .mouseEntered, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                       windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                                       trackingNumber: Int(bitPattern: Unmanaged.passUnretained(area).toOpaque()), userData: nil),
                  let moved = NSEvent.mouseEvent(with: .mouseMoved, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0) else { continue }
            owner.mouseEntered(with: entered)
            owner.mouseMoved(with: moved)
        }
        settle()
    }

    private static func expectCopied(_ item: HistoryItem, _ action: String) {
        settle()
        let copied = AppEnvironment.pasteboard.string(forType: .string)
        print("\(copied == item.clip.text ? "ok  " : "FAIL") \(action) copies \(item.preview.prefix(30).debugDescription)")
    }

    private static func render<V: View>(_ view: V, _ model: AppModel, _ name: String, dark: Bool, size: CGSize? = nil, interact: ((NSWindow) -> Void)? = nil) {
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let panel = dark ? Color(white: 0.16) : Color(white: 0.95)
        let host = NSHostingView(rootView: AnyView(view.environment(model).background(panel)))
        host.appearance = appearance
        let fitted = size ?? host.fittingSize
        host.frame = CGRect(origin: .zero, size: fitted)
        let window = KeyWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = appearance
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.makeKeyAndOrderFront(nil)
        host.layoutSubtreeIfNeeded()
        settle()
        if let interact {
            interact(window)
            settle()
            if size == nil { window.setContentSize(host.fittingSize) }
            settle()
        }
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        window.orderOut(nil)

        guard let png = rep.representation(using: .png, properties: [:]) else { return }
        try? png.write(to: URL(fileURLWithPath: directory!).appendingPathComponent("\(name).png"))
    }

    /// Borderless windows can't become key by default, and controls in a non-key window draw dimmed.
    private final class KeyWindow: NSWindow {
        override var canBecomeKey: Bool { true }
    }

    private static func sampleImage() -> Data {
        let image = NSImage(size: NSSize(width: 160, height: 120), flipped: false) { rect in
            NSGradient(starting: NSColor(red: 1, green: 0.85, blue: 0.7, alpha: 1), ending: NSColor(red: 0.95, green: 0.55, blue: 0.35, alpha: 1))?.draw(in: rect, angle: 90)
            NSColor(red: 0.96, green: 0.64, blue: 0.32, alpha: 1).setFill()
            NSBezierPath(ovalIn: NSRect(x: 55, y: 25, width: 50, height: 46)).fill()
            NSBezierPath(ovalIn: NSRect(x: 58, y: 58, width: 44, height: 40)).fill()
            return true
        }
        guard let tiff = image.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return Data() }
        return png
    }
}
#endif
