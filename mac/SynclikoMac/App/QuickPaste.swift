import AppKit
import Carbon
import Observation
import SwiftUI

/// What the held shortcut does in the panel, in order. The view takes it from here: it knows the list and what is selected.
@MainActor
@Observable
final class PanelKeys {
    enum Key { case next, pick }

    /// Goes up with every key.
    private(set) var count = 0
    @ObservationIgnored private var waiting: [Key] = []

    func send(_ key: Key) {
        waiting.append(key)
        count += 1
    }

    func take() -> [Key] {
        defer { waiting = [] }
        return waiting
    }
}

/// Quick paste: a shortcut that shows Recent over whatever app is in front and pastes the picked clip there.
@MainActor
@Observable
final class QuickPaste {
    enum Choice: Equatable { case standard, off, custom(KeyShortcut) }

    /// The shortcut from Settings; `.standard` until the user picks or clears one.
    private(set) var choice: Choice
    private(set) var isVoiceOverOn = false
    /// macOS didn't take the shortcut.
    private(set) var isRefused = false
    /// Syncliko may press ⌘V, at least in some apps.
    private(set) var mayPaste = false
    /// Settings waits for a new shortcut. The old one doesn't work meanwhile, so it can be pressed there, too.
    var isRecording = false { didSet { if isRecording != oldValue { update() } } }

    var shortcut: KeyShortcut? {
        switch choice {
        case .custom(let shortcut): shortcut
        case .off: nil
        // VoiceOver's own commands start with ⌃⌥. And a test must not take the shortcut from the user's own Syncliko.
        case .standard: isVoiceOverOn || AppEnvironment.isUnderTest ? nil : .standard
        }
    }
    var isOn: Bool { shortcut != nil }
    /// The selected clip in full next to the list; stays as the user left it.
    private(set) var showsPreview = false

    /// False in UI previews: no shortcut, no saved settings.
    private let enabled: Bool
    private static let key = "quickPasteShortcut", previewKey = "quickPastePreview"
    @ObservationIgnored private weak var model: AppModel?
    @ObservationIgnored private lazy var hotKey = HotKey { [weak self] in self?.shortcutPressed() }
    @ObservationIgnored private var voiceOver: NSKeyValueObservation?
    @ObservationIgnored private var panel: FloatingPanel?
    @ObservationIgnored private var notice: FloatingPanel?
    @ObservationIgnored private var keys = PanelKeys()
    /// How many clips there were when the panel opened; its height comes from that.
    @ObservationIgnored private var clips = 0
    /// It opened over Spotlight or the like. That isn't the active app, so ⌘V would go to the one behind it.
    @ObservationIgnored private var isOverFloatingApp = false

    /// After the shortcut opened the panel and as long as its ⌃⌥ stay down, it works like ⌘Tab.
    private enum Hold { case none, opened, cycling }
    @ObservationIgnored private var hold = Hold.none
    @ObservationIgnored private var holdTimer: Timer?
    /// Tests press them here.
    @ObservationIgnored var heldModifiers: () -> NSEvent.ModifierFlags = { NSEvent.modifierFlags }
    /// And keep the panel off the screen here.
    @ObservationIgnored var present: (FloatingPanel) -> Void = { $0.show() }

    init(enabled: Bool = true) {
        self.enabled = enabled
        // Saved as "" when it was cleared.
        let saved = enabled ? UserDefaults.standard.string(forKey: Self.key) : nil
        choice = saved.map { KeyShortcut(saved: $0).map(Choice.custom) ?? .off } ?? .standard
        if enabled {
            isVoiceOverOn = NSWorkspace.shared.isVoiceOverEnabled
            showsPreview = UserDefaults.standard.bool(forKey: Self.previewKey)
        }
    }

    func start(_ model: AppModel) {
        self.model = model
        guard enabled else { return }
        voiceOver = NSWorkspace.shared.observe(\.isVoiceOverEnabled) { [weak self] _, _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.isVoiceOverOn = NSWorkspace.shared.isVoiceOverEnabled
                    self?.update()
                }
            }
        }
        update()
    }

    /// Nil turns quick paste off.
    func choose(_ shortcut: KeyShortcut?) {
        choice = shortcut.map(Choice.custom) ?? .off
        guard enabled else { return }
        UserDefaults.standard.set(shortcut?.saved ?? "", forKey: Self.key)
        update()
    }

    private func update() {
        guard enabled else { return }
        isRefused = !hotKey.register(isRecording ? nil : shortcut)
    }

    // MARK: Panel

    /// Opens the panel. Pressed again with the modifiers still down, it goes to the next clip, and letting go of them picks
    /// that one; otherwise it closes the panel.
    func shortcutPressed() {
        if panel != nil, hold != .none {
            hold = .cycling
            return keys.send(.next)
        }
        if close() { return }
        open()
        guard panel != nil, let modifiers = shortcut?.modifiers, !modifiers.isEmpty else { return }
        hold = .opened
        // Looked up rather than told by events: those come only once the panel has the keyboard, and a quick hand is faster.
        let timer = Timer(timeInterval: 0.02, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.checkHold(modifiers) } }
        RunLoop.main.add(timer, forMode: .common)
        holdTimer = timer
    }

    private func checkHold(_ modifiers: NSEvent.ModifierFlags) {
        let held = heldModifiers().intersection(modifiers)
        switch hold {
        case .none: endHold()
        case .opened: if held != modifiers { endHold() }
        // All of them: a ⌃ still down would turn ⌘V into something else in some apps.
        case .cycling: if held.isEmpty { endHold(); keys.send(.pick) }
        }
    }

    /// With the shortcut's modifiers down, Esc and Return mean nothing to the search field, or something else.
    private func handle(_ event: NSEvent) -> Bool {
        guard hold != .none else { return false }
        switch Int(event.keyCode) {
        // Whatever is in the search field: the hand is about to let go, and that would pick.
        case kVK_Escape: _ = close()
        // Picks on letting go: before that, ⌘V would come out as ⌃⌥⌘V.
        case kVK_Return, kVK_ANSI_KeypadEnter: hold = .cycling
        default: return false
        }
        return true
    }

    private func endHold() {
        hold = .none
        holdTimer?.invalidate()
        holdTimer = nil
    }

    func togglePreview() {
        showsPreview.toggle()
        if enabled { UserDefaults.standard.set(showsPreview, forKey: Self.previewKey) }
        panel?.resize(to: QuickPasteView.size(clips: clips, preview: showsPreview))
    }

    /// False if it isn't open.
    func close() -> Bool {
        guard let panel else { return false }
        panel.close()
        return true
    }

    func open() {
        guard let model, panel == nil else { return }
        notice?.close()
        // Before the panel takes the keyboard.
        isOverFloatingApp = !AppEnvironment.isUnderTest && NSWorkspace.shared.frontmostApplication.map(Pasting.isBehindAnother) == true
        model.refreshPasteboardAccess()
        clips = model.history.count
        keys = PanelKeys()
        let view = QuickPasteView(clips: clips, onPick: { [weak self] in self?.pick($0) }, onCopy: { [weak self] in self?.copy($0) }, keys: keys)
        let panel = FloatingPanel(view.environment(model), takesKeyboard: true)
        panel.onKey = { [weak self] in self?.handle($0) ?? false }
        panel.onClose = { [weak self] in
            self?.panel = nil
            self?.endHold()
        }
        self.panel = panel
        present(panel)
    }

    private func pick(_ item: HistoryItem) {
        model?.restore(item)
        panel?.close()
        // Syncliko didn't become the active app, so this is where the user was. (Unless that was Syncliko's own window.)
        guard !AppEnvironment.isUnderTest, let app = NSWorkspace.shared.frontmostApplication, app != .current, !isOverFloatingApp else {
            return showNotice(offersPasting: false)
        }
        guard Pasting.isAllowed(in: app) else { return showNotice(offersPasting: true) }
        // Once the closed panel has given the keyboard back.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { Pasting.pressCommandV() }
    }

    private func copy(_ item: HistoryItem) {
        model?.restore(item)
        panel?.close()
        showNotice(offersPasting: false)
    }

    // MARK: Pasting

    /// The clip was copied but not pasted: says so for a moment, without taking the keyboard.
    private func showNotice(offersPasting: Bool) {
        let view = CopiedNotice(allow: offersPasting ? { [weak self] in self?.askForPermission() } : nil, onDone: { [weak self] in self?.notice?.close() })
        let notice = FloatingPanel(view, takesKeyboard: false)
        notice.onClose = { [weak self] in self?.notice = nil }
        self.notice = notice
        present(notice)
        AccessibilityNotification.Announcement(String(localized: "Copied. Press ⌘V to paste")).post()
    }

    func askForPermission() {
        notice?.close()
        Pasting.ask()
        model?.openPrivacySettings("Privacy_Accessibility")
    }

    func refreshPermission() {
        if enabled { mayPaste = AXIsProcessTrusted() }
    }

    #if DEBUG
    func setPreview(_ choice: Choice, voiceOver: Bool = false, refused: Bool = false, mayPaste: Bool = true) {
        self.choice = choice
        isVoiceOverOn = voiceOver
        isRefused = refused
        self.mayPaste = mayPaste
    }

    func setPreview(_ panel: FloatingPanel?) { self.panel = panel }
    func setPreview(showsPreview: Bool) { self.showsPreview = showsPreview }
    #endif
}

/// Shows a view over all apps and spaces, full-screen ones included, without making Syncliko the active app: the one the
/// user works in stays in front. Shown once; every opening makes a new one, so nothing is left from the last time.
final class FloatingPanel: NSPanel {
    var onClose: () -> Void = {}
    /// Gets every key before the content does; true if that was all.
    var onKey: (NSEvent) -> Bool = { _ in false }
    private let takesKeyboard: Bool
    private var isClosed = false

    init(_ content: some View, takesKeyboard: Bool) {
        self.takesKeyboard = takesKeyboard
        let host = PanelHostingView(rootView: content)
        let frame = NSRect(origin: .zero, size: host.fittingSize)
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        title = "Syncliko" // for VoiceOver
        isFloatingPanel = true
        level = .statusBar // above Spotlight and other apps' floating windows
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        animationBehavior = .none // the keyboard goes back to the app at once, before the paste
        isOpaque = false
        backgroundColor = .clear

        let background = NSVisualEffectView(frame: frame)
        background.material = .popover
        background.state = .active // as in a key window of the active app
        background.maskImage = Self.mask(radius: Self.cornerRadius)
        host.frame = frame
        for view in [background, host] { view.autoresizingMask = [.width, .height] }
        // Next to the background, not in it: there its greys would be mixed with whatever the panel floats over.
        let content = NSView(frame: frame)
        content.subviews = [background, host]
        contentView = content
    }

    static let cornerRadius: CGFloat = 16

    private static func mask(radius: CGFloat) -> NSImage {
        let side = radius * 2 + 1
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        image.resizingMode = .stretch
        return image
    }

    /// On the screen with the pointer.
    func show() {
        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? .main
        if let screen { setFrameOrigin(Self.origin(of: frame.size, on: screen.visibleFrame)) }
        if takesKeyboard { makeKeyAndOrderFront(nil) } else { orderFrontRegardless() }
    }

    /// In the middle, a fifth of the way down.
    static func origin(of size: NSSize, on screen: NSRect) -> NSPoint {
        NSPoint(x: (screen.midX - size.width / 2).rounded(), y: max(screen.minY, (screen.maxY - screen.height * 0.2 - size.height).rounded()))
    }

    /// The top left corner stays where it is, unless the panel would leave the screen.
    func resize(to size: NSSize) {
        setFrame(Self.frame(frame, resizedTo: size, on: screen?.visibleFrame), display: true)
        invalidateShadow()
    }

    static func frame(_ frame: NSRect, resizedTo size: NSSize, on screen: NSRect?) -> NSRect {
        var new = NSRect(x: frame.minX, y: frame.maxY - size.height, width: size.width, height: size.height)
        if let screen {
            new.origin.x = max(screen.minX, min(new.minX, screen.maxX - size.width))
            new.origin.y = max(screen.minY, new.minY)
        }
        return new
    }

    override var canBecomeKey: Bool { takesKeyboard }

    override func sendEvent(_ event: NSEvent) {
        guard event.type == .keyDown else { return super.sendEvent(event) }
        if onKey(event) { return }
        // Esc is Esc, also with a key of the shortcut still down: ⌥⎋ would complete words, and ⌃⎋ do nothing.
        super.sendEvent(Int(event.keyCode) == kVK_Escape ? Self.withoutModifiers(event) : event)
    }

    private static func withoutModifiers(_ event: NSEvent) -> NSEvent {
        guard !event.modifierFlags.isDisjoint(with: [.control, .option, .shift]) else { return event }
        return NSEvent.keyEvent(with: .keyDown, location: event.locationInWindow, modifierFlags: [], timestamp: event.timestamp, windowNumber: event.windowNumber,
                                context: nil, characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: event.isARepeat, keyCode: event.keyCode) ?? event
    }

    /// Esc.
    override func cancelOperation(_ sender: Any?) { close() }
    /// ⌘W.
    override func performClose(_ sender: Any?) { close() }
    /// A click outside, or another app came to the front.
    override func resignKey() {
        super.resignKey()
        close()
    }

    override func close() {
        guard !isClosed else { return }
        isClosed = true
        super.close()
        onClose()
        // Often called by a button inside: the panel has to outlive the click.
        DispatchQueue.main.async { withExtendedLifetime(self) {} }
    }
}

/// Takes clicks although Syncliko isn't the active app and the panel may not have the keyboard.
private final class PanelHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
