#if DEBUG
import AppKit
import Carbon
import SwiftUI
import SynclikoProtocol
import SynclikoTransport
import UniformTypeIdentifiers

/// Debug builds only: renders every screen to PNG on made-up data and quits, for reviewing the UI
/// without real devices or real clipboard history:
///   Syncliko.app/Contents/MacOS/Syncliko -SynclikoSnapshot /tmp/shots [-AppleLanguages '(en)'] [-SynclikoSnapshotOnly panel]
/// The preview model never starts the server, reads the Keychain or writes settings.
@MainActor
enum Snapshot {
    nonisolated static var directory: String? { UserDefaults.standard.string(forKey: "SynclikoSnapshot") }

    static func makeModel() -> AppModel { AppModel(preview: [], history: []) }

    static func run(_ model: AppModel) {
        guard let directory else { return }
        let dir = URL(fileURLWithPath: directory, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let fold = Device(id: String(repeating: "a1", count: 32), name: "Galaxy Z Fold 8", addedAt: Date(timeIntervalSinceNow: -12 * 86_400))
        let tablet = Device(id: String(repeating: "b2", count: 32), name: "Galaxy Tab S11", addedAt: Date(timeIntervalSinceNow: -40 * 86_400))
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

        model.quickPaste.setPreview(.custom(.standard))
        if UserDefaults.standard.string(forKey: "SynclikoSnapshotOnly") == "panel" {
            model.setPreview(devices: [fold, tablet], history: history, access: .alwaysAllow)
            checkQuickPasteRules()
            checkPanel(model)
            checkHeldShortcut(model, history)
            for dark in [true, false] { renderQuickPaste(model, history, dark ? "dark" : "light", dark: dark) }
            exit(0)
        }
        checkRecentRules(model, history)
        checkLocalCopies(model, fold)
        checkQuickPasteRules()
        checkPanel(model)
        checkHeldShortcut(model, history)
        checkFiles(model, fold, tablet)
        checkNetwork()

        for dark in [true, false] {
            let suffix = dark ? "dark" : "light"
            model.setPreview(devices: [fold, tablet], history: history, pairing: .some(nil))
            model.previewOnline = [fold.id]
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
                type("table", in: window)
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
                type("table", in: window)
                key(NSDownArrowFunctionKey, code: 125, in: window)
            }
            model.previewOnline = []
            model.setPreview(devices: [fold], history: [])
            render(MenuView(), model, "menu-asleep-\(suffix)", dark: dark)
            model.setPreview(devices: [], history: [])
            render(MenuView(), model, "menu-new-\(suffix)", dark: dark)
            model.setPreview(devices: [fold], history: Array(history.prefix(2)))
            model.previewOnline = [fold.id]
            model.updates.setPreview(.init(version: "0.4.0", page: UpdateChecker.releasesPage, download: nil))
            render(MenuView(), model, "menu-update-\(suffix)", dark: dark)
            model.updates.setPreview(nil, checked: Date(timeIntervalSinceNow: -3 * 3600))
            model.setPreview(devices: [], history: [], fromAnotherMac: true)
            render(MenuView(), model, "menu-another-mac-\(suffix)", dark: dark)
            render(DevicesSettings(), model, "settings-another-mac-\(suffix)", dark: dark, size: CGSize(width: 500, height: 420))
            model.setPreview(devices: [fold], fromAnotherMac: false)
            model.setPreview(history: [], candidate: .some(candidate), access: .default, removed: history)
            render(MenuView(), model, "menu-attention-\(suffix)", dark: dark)
            render(PairingView(), model, "pairing-confirm-\(suffix)", dark: dark)
            model.setPreview(candidate: .some(nil), outcome: .some(.failed), access: .alwaysAllow, removed: [])
            render(PairingView(), model, "pairing-failed-\(suffix)", dark: dark)

            model.setPreview(devices: [fold, tablet], history: history)
            model.previewOnline = [fold.id]
            let settings = CGSize(width: 500, height: 420)
            render(GeneralSettings(), model, "settings-general-\(suffix)", dark: dark, size: settings)
            render(GeneralSettings(), model, "settings-general-all-\(suffix)", dark: dark, size: CGSize(width: 500, height: 1000))
            render(RecentSettings(), model, "settings-recent-\(suffix)", dark: dark, size: settings)
            render(DevicesSettings(), model, "settings-devices-\(suffix)", dark: dark, size: settings)
            render(AboutSettings(), model, "settings-about-\(suffix)", dark: dark, size: settings)
            // Lowering the limit offers an undo that restores the clips and the limit; the check runs on every render.
            model.historyLimit = 0
            render(GeneralSettings(), model, "settings-limit-\(suffix)", dark: dark, size: settings)
            model.undoRemoval()
            precondition(model.historyLimit == 30 && model.history == history.sorted { $0.date > $1.date }, "undo of a lower limit")
            renderQuickPaste(model, history, suffix, dark: dark)
            renderFiles(model, fold, tablet, history, suffix, dark: dark)
            model.setPreview(pairing: .some(PairingSession(invite: invite, expiresAt: Date(timeIntervalSinceNow: 272))))
            render(PairingView(), model, "pairing-old-\(suffix)", dark: dark)
            model.setPreview(pairing: .some(nil))
            renderNetwork(model, fold, tablet, history, suffix, dark: dark)
        }
        exit(0)
    }

    // MARK: Quick paste

    private static func renderQuickPaste(_ model: AppModel, _ history: [HistoryItem], _ suffix: String, dark: Bool) {
        let quickPaste = model.quickPaste, items = history.filter(\.pinned) + history.filter { !$0.pinned }
        var picked: [HistoryItem] = [], copied: [HistoryItem] = []
        func panel(_ name: String, interact: ((NSWindow) -> Void)? = nil) {
            render(QuickPasteView(clips: model.history.count, onPick: { picked.append($0) }, onCopy: { copied.append($0) }), model, "panel-\(name)-\(suffix)", dark: dark, interact: interact)
        }
        func expect(_ item: HistoryItem, _ action: String, _ act: () -> Void) {
            picked = []
            act()
            settle()
            check(picked == [item], "quick paste: \(action) picks \(item.preview.prefix(20).debugDescription)")
        }

        let local = HistoryItem(clip: .text("git rebase --onto main feature", origin: "mac"), direction: .sent, peerName: nil, date: Date(timeIntervalSinceNow: -90))
        let more = (1...4).map { HistoryItem(clip: .text("Meeting notes, part \($0)", origin: "mac"), direction: .sent, peerName: nil, date: Date(timeIntervalSinceNow: -30 * 3600 - Double($0))) }
        model.setPreview(history: history + [local] + more)
        panel("list")
        model.setPreview(history: history)
        panel("short") { window in
            expect(items[0], "Return") { key(NSCarriageReturnCharacter, code: 36, in: window) }
            expect(items[3], "⌘4") { press("4", in: window) }
            expect(items[1], "a click") { click(CGPoint(x: 200, y: 53 + 6 + 48 + 24), in: window) }
            key(NSDownArrowFunctionKey, code: 125, in: window)
            key(NSDownArrowFunctionKey, code: 125, in: window)
            settle()
            expect(items[2], "Return after two arrows") { key(NSCarriageReturnCharacter, code: 36, in: window) }
        }
        model.setPreview(history: Array(history.prefix(3)))
        panel("arrival") { window in
            // Something new arrives on top: what the user is about to pick stays selected.
            model.setPreview(history: [local] + model.history)
            settle()
            expect(history[0], "Return after a new clip arrived") { key(NSCarriageReturnCharacter, code: 36, in: window) }
        }
        model.setPreview(history: history)
        panel("search") { window in
            type("table", in: window)
            key(NSDownArrowFunctionKey, code: 125, in: window)
            settle()
            expect(history[4], "Return on the second result") { key(NSCarriageReturnCharacter, code: 36, in: window) }
        }
        panel("nothing") { type("zzz", in: $0) }
        panel("keys") { window in
            if let event = keyEvent("\r", code: UInt16(kVK_Return), modifiers: .option, in: window) { window.sendEvent(event) }
            settle()
            check(copied == [items[0]] && picked == [history[4]], "quick paste: ⌥↩ only copies")
            if let event = keyEvent("\r", code: UInt16(kVK_Return), modifiers: [.control, .option], in: window) { window.sendEvent(event) }
            settle()
            check(copied == [items[0]], "but not with ⌃, too")
            key(NSDownArrowFunctionKey, code: 125, in: window)
            settle()
            press("p", in: window)
            settle()
            check(model.history.filter(\.pinned).map(\.id) == [items[1].id, items[0].id], "⌘P pins the selected clip")
            press("p", in: window)
            settle()
            check(model.history.filter(\.pinned) == [items[0]], "and unpins it")
            // As it comes from the keyboard: the search field would take it, too.
            if let event = keyEvent("\u{7F}", code: UInt16(kVK_Delete), modifiers: .command, in: window) { NSApp.sendEvent(event) }
            settle()
            check(!model.history.contains { $0.id == items[1].id } && model.history.count == history.count - 1, "⌘⌫ deletes it")
            expect(items[2], "Return after that") { key(NSCarriageReturnCharacter, code: 36, in: window) }
            press("z", in: window)
            settle()
            check(model.history.contains { $0.id == items[1].id }, "⌘Z brings it back")
            for _ in 0..<2 { if let event = keyEvent("\u{7F}", code: UInt16(kVK_Delete), modifiers: .command, in: window) { NSApp.sendEvent(event) } }
            settle()
            check(Set(history.map(\.id)).subtracting(model.history.map(\.id)) == [items[2].id, items[3].id], "⌘⌫ twice deletes the selected clip and the next one")
            press("z", in: window)
            settle()
            check(Set(model.history.map(\.id)) == Set(history.map(\.id)), "and ⌘Z brings back both")
        }
        model.setPreview(history: history, removed: [])

        let story = (1...300).map { "Line \($0) of the minutes." }.joined(separator: "\n") + "\nThe Lighthouse budget is approved."
        let long = HistoryItem(clip: .text(story, origin: "mac"), direction: .received, peerName: "Galaxy Z Fold 8", date: Date(timeIntervalSinceNow: -7 * 60))
        let secret = HistoryItem(clip: .text(story + " Second copy.", origin: "mac", sensitive: true), direction: .sent, peerName: nil, date: Date(timeIntervalSinceNow: -8 * 60))
        model.setPreview(history: history + [long, secret])
        panel("deep-search") { window in
            type("lighthouse", in: window)
            settle()
            expect(long, "Return on a word far down in a long text") { key(NSCarriageReturnCharacter, code: 36, in: window) }
            key(NSDownArrowFunctionKey, code: 125, in: window)
            settle()
            expect(long, "Return below it, as the secret one isn't found,") { key(NSCarriageReturnCharacter, code: 36, in: window) }
        }
        panel("deep-phrase") { window in
            type("the minutes.  the lighthouse", in: window)
            settle()
            expect(long, "Return on words from the end of one line and the beginning of the next") { key(NSCarriageReturnCharacter, code: 36, in: window) }
        }
        // Visible in the row, although it's behind what fits there.
        panel("search-far") { type("line 9 of", in: $0) }
        panel("deep-nothing") { window in
            type("lighthouses", in: window)
            settle()
        }

        do {
            let image = history[2]
            quickPaste.setPreview(showsPreview: true)
            model.setPreview(history: [long] + history.filter { !$0.pinned })
            panel("preview-text") { window in
                for _ in 0..<2 { key(NSDownArrowFunctionKey, code: 125, in: window) }
                settle()
            }
            // Still the first clip, which is selected.
            panel("preview-hover") { movePointer(to: CGPoint(x: 200, y: 53 + 6 + 48 * 2 + 24), in: $0) }
            model.setPreview(history: [image])
            panel("preview-image")
            model.setPreview(history: [history[3]])
            panel("preview-secret")
            model.setPreview(history: [long])
            panel("preview-long")
            model.setPreview(history: [])
            panel("preview-empty")
            quickPaste.setPreview(showsPreview: false)
        }
        model.setPreview(history: history)
        panel("hover") { movePointer(to: CGPoint(x: 200, y: 53 + 6 + 48 * 2 + 24), in: $0) }
        model.setPreview(removed: [local])
        panel("undo")
        model.setPreview(access: .default, removed: [])
        panel("no-access")
        model.setPreview(history: [])
        panel("empty-no-access")
        model.setPreview(access: .alwaysAllow)
        panel("empty")
        let devices = model.devices
        model.setPreview(devices: [])
        check(model.recentGap == .noDevice, "with nothing paired, the panel doesn't ask to copy something")
        panel("empty-no-device")
        model.setPreview(devices: devices)
        model.isPaused = true
        panel("empty-paused")
        model.isPaused = false
        model.historyLimit = 0
        panel("empty-off")
        model.historyLimit = 30
        model.setPreview(history: history, removed: [])

        renderWindow(model, "panel-window-\(suffix)", dark: dark)

        render(CopiedNotice(allow: {}, onDone: {}), model, "notice-allow-\(suffix)", dark: dark)
        render(CopiedNotice(allow: nil, onDone: {}), model, "notice-\(suffix)", dark: dark)

        func section(_ name: String, interact: ((NSWindow) -> Void)? = nil) {
            render(Form { QuickPasteSection(quickPaste: quickPaste) }.formStyle(.grouped), model, "shortcut-\(name)-\(suffix)", dark: dark,
                   size: CGSize(width: 500, height: 240), interact: interact)
        }
        /// Starts recording and presses keys. (Through the app: that's where the recorder listens.)
        func record(_ keys: [(code: Int, modifiers: NSEvent.ModifierFlags)], in window: NSWindow) {
            click(CGPoint(x: 395, y: 58), in: window)
            settle()
            for (code, modifiers) in keys {
                if let event = keyEvent("x", code: UInt16(code), modifiers: modifiers, in: window) { NSApp.sendEvent(event) }
            }
            settle()
        }
        section("allowed")
        quickPaste.setPreview(.custom(.standard), mayPaste: false)
        section("on") { window in
            record([(kVK_ANSI_B, [.command, .shift])], in: window)
            check(quickPaste.shortcut == KeyShortcut(keyCode: kVK_ANSI_B, modifiers: [.command, .shift]) && !quickPaste.isRecording, "the recorder takes ⇧⌘B")
            record([(kVK_Escape, [])], in: window)
            check(quickPaste.shortcut?.keyCode == kVK_ANSI_B && !quickPaste.isRecording, "Esc keeps the shortcut")
            record([(kVK_ANSI_K, .option), (kVK_ANSI_V, .command)], in: window)
            check(quickPaste.shortcut?.keyCode == kVK_ANSI_B && quickPaste.isRecording, "the recorder refuses ⌥K and ⌘V and waits on")
            if let event = keyEvent("", code: UInt16(kVK_Escape), modifiers: [], in: window) { NSApp.sendEvent(event) }
            record([(kVK_Delete, [])], in: window)
            check(quickPaste.choice == .off && !quickPaste.isRecording, "Delete clears it")
            quickPaste.setPreview(.custom(.standard), mayPaste: false)
        }
        for (name, keys) in [("recording", []), ("problem", [(kVK_ANSI_K, .option)])] as [(String, [(Int, NSEvent.ModifierFlags)])] {
            var window: NSWindow?
            section(name) { record(keys, in: $0); window = $0 }
            window?.resignKey()
            check(!quickPaste.isRecording, "leaving the window ends recording")
        }
        quickPaste.setPreview(.standard, voiceOver: true)
        section("voiceover")
        quickPaste.setPreview(.custom(KeyShortcut(keyCode: kVK_Space, modifiers: .command)))
        section("system")
        quickPaste.setPreview(.off)
        section("off")
        quickPaste.setPreview(.custom(.standard))
    }

    /// The panel in its own window, off the screen and without the keyboard: it would take that from whoever is typing.
    private static func renderWindow(_ model: AppModel, _ name: String, dark: Bool) {
        var closed = false
        let panel = FloatingPanel(QuickPasteView(clips: model.history.count, onPick: { _ in }).environment(model), takesKeyboard: true)
        panel.onClose = { closed = true }
        panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        panel.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        panel.orderFrontRegardless()
        type("table", in: panel)
        save(panel.contentView!, name)
        key(0x1B, code: UInt16(kVK_Escape), in: panel)
        settle()
        check(!closed && (panel.firstResponder as? NSTextView)?.string == "", "Esc clears the search first")
        if let event = keyEvent("\u{1B}", code: UInt16(kVK_Escape), modifiers: dark ? .option : [], in: panel) { panel.sendEvent(event) }
        check(closed, "and then closes the panel\(dark ? ", also with ⌥ down" : "")")
        panel.close()
    }

    private static func checkPanel(_ model: AppModel) {
        func isClosed(after action: (FloatingPanel) -> Void) -> Bool {
            var closed = 0
            let panel = FloatingPanel(Text("Panel").frame(width: 200, height: 100), takesKeyboard: true)
            panel.onClose = { closed += 1 }
            check(panel.frame.size == CGSize(width: 200, height: 100) && panel.canBecomeKey && !panel.canBecomeMain, "the panel fits its content and takes the keyboard only")
            action(panel)
            action(panel)
            return closed == 1
        }
        check(isClosed { $0.cancelOperation(nil) }, "Esc closes the panel, once")
        check(isClosed { $0.performClose(nil) }, "so does ⌘W")
        check(isClosed { $0.resignKey() }, "so does a click outside")
        // ⌘Q takes the way it takes in the app. If that quits Syncliko, there is no one left to say so but this.
        let quit = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in print("FAIL ⌘Q in the panel quits Syncliko") }
        check(isClosed { panel in
            model.quickPaste.setPreview(panel)
            if let event = keyEvent("q", code: UInt16(kVK_ANSI_Q), modifiers: .command, in: panel) { NSApp.sendEvent(event) }
            settle()
        }, "and so does ⌘Q, which is meant for the app in front")
        model.quickPaste.setPreview(nil)
        check(!model.quickPaste.close(), "without a panel, ⌘Q is for Syncliko")
        NotificationCenter.default.removeObserver(quit)
        check(!FloatingPanel(Text("Notice"), takesKeyboard: false).canBecomeKey, "the notice leaves the keyboard to the app")
        let screen = NSRect(x: 1000, y: 100, width: 1000, height: 1000)
        check(FloatingPanel.origin(of: NSSize(width: 500, height: 400), on: screen) == NSPoint(x: 1250, y: 500), "the panel opens in the upper middle")
        check(FloatingPanel(Text("Panel"), takesKeyboard: true).level.rawValue > NSWindow.Level.floating.rawValue, "over other apps' floating windows")
        check(FloatingPanel.origin(of: NSSize(width: 500, height: 900), on: screen).y == 100, "and stays on a low screen")
    }

    /// The whole way from the shortcut to the clipboard, with the panel off the screen.
    private static func checkHeldShortcut(_ model: AppModel, _ history: [HistoryItem]) {
        let quickPaste = model.quickPaste, pasteboard = AppEnvironment.pasteboard
        let items = history.filter(\.pinned) + history.filter { !$0.pinned }
        var shown: [FloatingPanel] = [], held: NSEvent.ModifierFlags = []
        let present = quickPaste.present, modifiers = quickPaste.heldModifiers
        quickPaste.present = { panel in
            panel.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
            panel.orderFrontRegardless()
            shown.append(panel)
        }
        quickPaste.heldModifiers = { held }
        quickPaste.setPreview(.custom(.standard))
        quickPaste.start(model)
        model.setPreview(history: history)
        /// Presses the shortcut so many times without letting go of ⌃⌥.
        func start(_ presses: Int) {
            pasteboard.clearContents()
            shown = []
            held = [.control, .option]
            quickPaste.shortcutPressed()
            settle()
            for _ in 1..<presses { quickPaste.shortcutPressed() }
        }
        /// The panel is gone and only the notice is there, or nothing.
        func finish() {
            for panel in shown { panel.close() }
            _ = quickPaste.close()
        }
        func isOpen() -> Bool { shown.first?.isVisible == true }

        start(3)
        settle()
        check(isOpen() && pasteboard.string(forType: .string) == nil, "with ⌃⌥ down, V goes down the list and picks nothing yet")
        held = .control
        settle()
        check(isOpen(), "nor with one of them still down")
        held = []
        settle()
        check(!isOpen() && pasteboard.string(forType: .string) == items[2].clip.text, "letting go picks the third clip after three presses")
        finish()

        start(1)
        for _ in 0...items.count { quickPaste.shortcutPressed() }
        held = []
        settle()
        check(pasteboard.string(forType: .string) == items[1].clip.text, "after the last clip comes the first, also if nobody waits for the screen")
        finish()

        start(1)
        held = []
        settle()
        check(isOpen(), "letting go after one press leaves the panel open")
        held = [.control, .option]
        quickPaste.shortcutPressed()
        settle()
        check(!isOpen() && pasteboard.string(forType: .string) == nil, "and the next press closes it")
        finish()

        start(2)
        shown.first?.cancelOperation(nil)
        held = []
        settle()
        check(!isOpen() && shown.count == 1 && pasteboard.string(forType: .string) == nil, "Esc gives up, whatever is let go after that")
        finish()

        /// A key pressed with the shortcut's modifiers still down.
        func pressHeld(_ code: Int, _ character: String) {
            guard let panel = shown.first, let event = keyEvent(character, code: UInt16(code), modifiers: held, in: panel) else { return }
            panel.sendEvent(event)
            settle()
        }
        for presses in [1, 3] {
            start(presses)
            if presses == 1, let panel = shown.first { type("table", in: panel) }
            pressHeld(kVK_Escape, "\u{1B}")
            check(!isOpen(), "Esc closes the panel with ⌃⌥ down, after \(presses) presses\(presses == 1 ? " and with something in the search" : "")")
            held = []
            settle()
            check(shown.count == 1 && pasteboard.string(forType: .string) == nil, "and letting go picks nothing then")
            finish()
        }

        start(1)
        pressHeld(kVK_Return, "\r")
        check(isOpen() && pasteboard.string(forType: .string) == nil, "Return with ⌃⌥ down waits")
        held = []
        settle()
        check(!isOpen() && pasteboard.string(forType: .string) == items[0].clip.text, "and letting go picks")
        finish()

        quickPaste.setPreview(.custom(KeyShortcut(keyCode: kVK_F5, modifiers: [])))
        start(2)
        settle()
        check(!isOpen(), "a shortcut that is a single key opens and closes")
        finish()

        quickPaste.setPreview(.custom(.standard))
        (quickPaste.present, quickPaste.heldModifiers) = (present, modifiers)

        let screen = NSRect(x: 0, y: 0, width: 1400, height: 900)
        let small = NSRect(x: 420, y: 400, width: 560, height: 300), wide = NSSize(width: 921, height: 380)
        check(FloatingPanel.frame(small, resizedTo: wide, on: screen) == NSRect(x: 420, y: 320, width: 921, height: 380), "the preview opens to the right and the list stays where it is")
        check(FloatingPanel.frame(NSRect(x: 700, y: 50, width: 560, height: 300), resizedTo: wide, on: screen).origin == NSPoint(x: 479, y: 0), "unless it would leave the screen")

        let text = String(repeating: "я", count: ClipPreview.limit)
        check(ClipPreview.beginning(of: Data(text.utf8)) == (text, true) && ClipPreview.beginning(of: Data((text + "!").utf8)) == (text, false), "the preview has the whole text or says that it hasn't")
        check(ClipPreview.beginning(of: Data(String(repeating: "👩‍👩‍👧", count: 9_000).utf8)).isAll == false, "also if its characters are big")
        check(HistoryItem.excerpt(of: Data("one\n\ntwo  Éclair three".utf8), around: "eclair") == "one two Éclair three" && HistoryItem.excerpt(of: Data("one".utf8), around: "two") == nil,
              "a search finds words as they are read")
        check(HistoryItem.excerpt(of: Data((text + " here " + text).utf8), around: "here")?.hasPrefix("…я") == true, "and shows what is around them")
        check(HistoryItem.oneLine(" two\u{A0} \r\n\tthree ") == "two three" && HistoryItem.excerpt(of: Data("one two\r\n\u{A0}three  four".utf8), around: "two three four") == "one two three four",
              "also across lines and different spaces")
        func item(_ text: String) -> HistoryItem { HistoryItem(clip: .text(text, origin: "mac"), direction: .sent, peerName: nil, date: Date()) }
        let far = item(String(repeating: "a ", count: 60) + "needle and more")
        check(far.matches("needle") && far.excerpt(around: "needle")?.hasPrefix("…a a") == true && far.excerpt(around: "needle")?.hasSuffix("a needle and more") == true,
              "a row shows the place that was found if it's too far to the right")
        check(item("a needle").excerpt(around: "needle") == nil && far.excerpt(around: "nothing") == nil, "and only then")

        var selection = ClipSelection()
        selection.keep(in: [])
        selection.keep(in: [items[1]])
        check(selection.id == items[1].id && selection.index(in: Array(items.prefix(3))) == 1, "the first result stays selected when others come above it")
        selection.move(to: 2, in: items)
        selection.keep(in: [far] + items)
        check(selection.id == items[2].id, "so does the selected clip when something is copied")
        let rest = [far] + items.filter { $0.id != items[2].id }
        check(selection.index(in: rest) == 3, "if it goes, the next one is selected")
        selection.keep(in: rest)
        check(selection.id == items[3].id && selection.index(in: [far, items[0]]) == 1 && selection.index(in: []) == 0, "or the last one")
    }

    private static func checkQuickPasteRules() {
        let v = KeyShortcut(keyCode: kVK_ANSI_V, modifiers: [.option, .control, .function, .capsLock])
        check(v == KeyShortcut(saved: "6144-9") && v.saved == "6144-9", "a shortcut survives saving")
        check(["", "9", "x-9", "6144-500"].allSatisfy { KeyShortcut(saved: $0) == nil }, "nonsense isn't a shortcut")

        let sources = TISCreateInputSourceList([kTISPropertyInputSourceType as String: kTISTypeKeyboardLayout as String] as CFDictionary, true).takeRetainedValue() as? [TISInputSource] ?? []
        func layout(_ name: String) -> KeyboardLayout? {
            sources.first { source in
                TISGetInputSourceProperty(source, kTISPropertyInputSourceID).map { Unmanaged<CFString>.fromOpaque($0).takeUnretainedValue() as String } == "com.apple.keylayout.\(name)"
            }.flatMap(KeyboardLayout.init)
        }
        let us = layout("US"), russian = layout("Russian"), dvorak = layout("Dvorak"), mixed = layout("DVORAK-QWERTYCMD")
        check(v.label(in: us) == "⌃⌥V" && KeyShortcut(keyCode: kVK_F5, modifiers: [.shift, .command]).label(in: us) == "⇧⌘F5", "shortcuts read as in menus")
        check(us?.keyCode(typing: "v") == 9 && dvorak?.keyCode(typing: "v") == 47, "V is found where the layout has it")
        check([us, russian, mixed].allSatisfy { $0?.keyCode(typing: "v", holding: .command) == 9 } && dvorak?.keyCode(typing: "v", holding: .command) == 47,
              "and so is the V of ⌘V, also in Russian and in Dvorak – QWERTY ⌘")

        func problem(_ code: Int, _ modifiers: NSEvent.ModifierFlags, _ layout: KeyboardLayout?) -> KeyShortcut.Problem? { KeyShortcut(keyCode: code, modifiers: modifiers).problem(in: layout) }
        check(problem(kVK_ANSI_K, [.option, .shift], us) == .needsCommandOrControl && problem(kVK_ANSI_K, [], us) == .needsCommandOrControl, "a shortcut needs ⌘ or ⌃")
        check(problem(kVK_ANSI_K, .control, us) == nil && problem(kVK_F6, [], us) == nil && problem(kVK_ANSI_V, [.command, .shift], us) == nil, "⌃K, F6 and ⇧⌘V are fine")
        check(problem(kVK_ANSI_V, .command, russian) == .neededForEditing && problem(47, .command, dvorak) == .neededForEditing && problem(9, .command, dvorak) == nil,
              "⌘V isn't, wherever the layout has it")
        func symbolic(_ enabled: Bool) -> [[String: Any]] {
            [[kHISymbolicHotKeyCode as String: 9, kHISymbolicHotKeyModifiers as String: controlKey | optionKey, kHISymbolicHotKeyEnabled as String: enabled]]
        }
        check(v.isEnabled(in: symbolic(true)) && !v.isEnabled(in: symbolic(false)) && !KeyShortcut(keyCode: 9, modifiers: .control).isEnabled(in: symbolic(true)),
              "a system shortcut counts while it's on")

        func version(_ major: Int, _ minor: Int) -> OperatingSystemVersion { .init(majorVersion: major, minorVersion: minor, patchVersion: 0) }
        let old = String(localized: "Accessibility"), new = String(localized: "Device Control and Data Access"), newest = String(localized: "System & App Protection Override")
        check([version(26, 4), version(27, 0), version(27, 2), version(27, 3), version(28, 0)].map { Pasting.pane($0) } == [old, new, new, newest, newest], "the permission's name by macOS version")
        check(!Pasting.isAllowed(.apiDisabled, trusted: true) && Pasting.isAllowed(.noValue, trusted: false) && !Pasting.isAllowed(.cannotComplete, trusted: false),
              "an app the user didn't allow gets no ⌘V")
        let safari = "/Applications/Safari.app"
        check(Pasting.isAnotherApp("/System/Library/CoreServices/Spotlight.app", than: safari), "Spotlight over Safari is noticed")
        check([safari, safari + "/Contents/Helpers/Web.app", "/System/Library/Frameworks/WebKit.framework/XPCServices/com.apple.WebKit.WebContent.xpc", nil]
            .allSatisfy { !Pasting.isAnotherApp($0, than: safari) } && !Pasting.isAnotherApp(safari, than: safari + "/Contents/Helpers/Web.app"), "but its own processes aren't another app")
        check(MacCheck.isAnotherOne(stored: "a", current: "b") && !MacCheck.isAnotherOne(stored: "a", current: "a") && !MacCheck.isAnotherOne(stored: nil, current: "b")
              && !MacCheck.isAnotherOne(stored: "a", current: nil), "data from another Mac is noticed, and only that")
    }

    /// Copies made while no phone is connected.
    private static func checkLocalCopies(_ model: AppModel, _ device: Device) {
        let pasteboard = AppEnvironment.pasteboard
        func copy(_ text: String, marked types: [String] = []) {
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
            for type in types { pasteboard.setString("", forType: .init(type)) }
            for _ in 0..<3 { settle() } // it's checked twice a second
        }
        func texts() -> [String?] { model.history.map(\.clip.text) }
        model.setPreview(devices: [], history: [])
        model.setPreviewWatching(true)
        copy("nothing paired")
        check(texts().isEmpty, "with nothing paired, no copy is kept")
        model.setPreview(devices: [device])
        model.setPreviewWatching(true)
        copy("one")
        copy("two")
        check(model.waitingForPhone, "with the phone away, the latest one waits for it")
        let transient = "org.nspasteboard.TransientType"
        copy("expanded", marked: [transient])
        check(texts() == ["two", "one"] && model.waitingForPhone, "what a program puts there for a moment isn't a copy, and the last one still waits")
        model.setPreview(devices: [])
        model.setPreviewWatching(true)
        check(!model.waitingForPhone, "but not for a phone that is added after it was removed")
        model.setPreview(devices: [device])
        model.setPreviewWatching(true)
        check(texts() == ["two", "one"] && model.history.allSatisfy { $0.peerName == nil }, "with quick paste on, copies go to Recent without a phone")
        copy("two")
        let copiedAt = model.history.first?.date
        copy("expanded", marked: [transient])
        copy("two")
        check(texts() == ["two", "one"] && model.history.first?.date == copiedAt, "and what it brings back isn't a new one")
        if let two = model.history.first { model.delete(two) }
        copy("expanded", marked: [transient])
        copy("two")
        check(texts() == ["one"], "nor does it return to Recent after it was deleted there")
        copy("two")
        check(texts() == ["two", "one"], "but copied again, it does")
        copy("expanded", marked: [transient])
        copy("three")
        check(texts() == ["three", "two", "one"], "and something else after a temporary copy is new")
        if let two = model.history.dropFirst().first {
            copy("expanded", marked: [transient])
            model.restore(two)
            for _ in 0..<3 { settle() }
        }
        check(texts() == ["two", "three", "one"], "so is what the user picks then")
        copy("from Raycast", marked: ["org.nspasteboard.AutoGeneratedType"])
        copy("password", marked: [transient, "org.nspasteboard.ConcealedType"])
        check(texts().prefix(2) == ["password", "from Raycast"] && model.history.first?.clip.header.sensitive == true, "but copies made in Raycast and passwords are")
        model.isPaused = true
        copy("paused")
        model.isPaused = false
        model.historyLimit = 0
        copy("no history")
        model.historyLimit = 30
        model.quickPaste.setPreview(.off)
        copy("shortcut off")
        model.quickPaste.setPreview(.custom(.standard))
        check(!texts().contains { ["paused", "no history", "shortcut off"].contains($0) }, "but not while paused, with Recent off, or without the shortcut")
        model.restore(HistoryItem(clip: .text("secret", origin: "mac", sensitive: true), direction: .sent, peerName: nil, date: Date()))
        for _ in 0..<3 { settle() }
        check(texts().first == "secret" && model.history.first?.clip.header.sensitive == true, "a picked clip moves to the top and stays secret")
        for (type, mime) in [(UTType.heic, "image/heic"), (.gif, "image/gif")] {
            let content = sampleImage(as: type)
            let image = HistoryItem(clip: Clip.make(kind: .image, mime: mime, content: content, origin: "android"), direction: .received, peerName: nil, date: Date(timeIntervalSinceNow: -60))
            model.setPreview(history: model.history + [image])
            let count = model.history.count
            model.restore(image)
            for _ in 0..<3 { settle() }
            let first = model.history.first
            check(!content.isEmpty && model.history.count == count && first?.clip.content == content && first?.clip.header.mime == mime && first?.id != image.id,
                  "so does a picked \(type.preferredFilenameExtension ?? ""), without becoming another image")
        }
        copy("two")
        check(texts().first == "two", "what is copied after that is read as usual")
        model.setPreviewWatching(false)
        model.setPreview(history: [], removed: [], waiting: false)
    }

    // MARK: Rules of Recent

    static func check(_ passed: Bool, _ rule: String) { print("\(passed ? "ok  " : "FAIL") \(rule)") }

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
        check(model.removedClips.count == 2, "removals add up")
        model.undoRemoval()
        check(model.history == byDate && model.removedClips.isEmpty, "and Undo brings back all of them")

        reset()
        model.historyLimit = 0
        model.setPreview(history: model.history + [again])
        model.delete(again)
        model.undoRemoval()
        check(model.historyLimit == 30 && model.history.count == byDate.count && model.history.contains(pinned), "also those that a lower limit removed, with the limit")
        reset()
    }

    // MARK: Interaction

    static func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.4)) }

    static func press(_ key: String, in window: NSWindow) {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window.windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key,
                                           isARepeat: false, keyCode: 0) else { return }
        _ = window.performKeyEquivalent(with: event)
    }

    static func key(_ character: Int, code: UInt16, in window: NSWindow) {
        if let event = keyEvent(String(UnicodeScalar(character)!), code: code, modifiers: [], in: window) { window.sendEvent(event) }
    }

    private static func keyEvent(_ characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags, in window: NSWindow) -> NSEvent? {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                         windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters,
                         isARepeat: false, keyCode: code)
    }

    /// Into the search field, once it has the focus.
    static func type(_ text: String, in window: NSWindow) {
        for _ in 0..<5 where !(window.firstResponder is NSTextView) { settle() }
        (window.firstResponder as? NSTextView)?.insertText(text, replacementRange: NSRange(location: 0, length: 0))
        settle()
    }

    /// `point` is measured from the top left corner of the window.
    static func click(_ point: CGPoint, in window: NSWindow) {
        let height = window.contentView?.bounds.height ?? 0
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: CGPoint(x: point.x, y: height - point.y), modifierFlags: [],
                                                 timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                                 eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0) else { return }
            window.sendEvent(event)
        }
    }

    /// What AppKit sends when the pointer enters the window and moves in it.
    static func movePointer(to point: CGPoint, in window: NSWindow) {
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

    static func render<V: View>(_ view: V, _ model: AppModel, _ name: String, dark: Bool, size: CGSize? = nil, interact: ((NSWindow) -> Void)? = nil) {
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
        save(host, name)
        window.orderOut(nil)
    }

    static func save(_ view: NSView, _ name: String) {
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { return }
        try? png.write(to: URL(fileURLWithPath: directory!).appendingPathComponent("\(name).png"))
    }

    /// Borderless windows can't become key by default, and controls in a non-key window draw dimmed.
    private final class KeyWindow: NSWindow {
        override var canBecomeKey: Bool { true }
    }

    static func sampleImage(as type: UTType) -> Data {
        let data = NSMutableData()
        guard let source = CGImageSourceCreateWithData(sampleImage() as CFData, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { return Data() }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : Data()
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
