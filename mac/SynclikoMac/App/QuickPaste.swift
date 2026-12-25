import AppKit
import Observation
import SwiftUI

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

    /// False in UI previews: no shortcut, no saved settings.
    private let enabled: Bool
    private static let key = "quickPasteShortcut"
    @ObservationIgnored private weak var model: AppModel?
    @ObservationIgnored private lazy var hotKey = HotKey { [weak self] in self?.toggle() }
    @ObservationIgnored private var voiceOver: NSKeyValueObservation?
    @ObservationIgnored private var panel: FloatingPanel?
    @ObservationIgnored private var notice: FloatingPanel?

    init(enabled: Bool = true) {
        self.enabled = enabled
        // Saved as "" when it was cleared.
        let saved = enabled ? UserDefaults.standard.string(forKey: Self.key) : nil
        choice = saved.map { KeyShortcut(saved: $0).map(Choice.custom) ?? .off } ?? .standard
        if enabled { isVoiceOverOn = NSWorkspace.shared.isVoiceOverEnabled }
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

    func toggle() {
        if !close() { open() }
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
        model.refreshPasteboardAccess()
        let panel = FloatingPanel(QuickPasteView(clips: model.history.count, onPick: { [weak self] in self?.pick($0) }).environment(model), takesKeyboard: true)
        panel.onClose = { [weak self] in self?.panel = nil }
        self.panel = panel
        panel.show()
    }

    private func pick(_ item: HistoryItem) {
        model?.restore(item)
        panel?.close()
        // Syncliko didn't become the active app, so this is where the user was. (Unless that was Syncliko's own window.)
        guard !AppEnvironment.isUnderTest, let app = NSWorkspace.shared.frontmostApplication, app != .current else {
            return showNotice(offersPasting: false)
        }
        guard Pasting.isAllowed(in: app) else { return showNotice(offersPasting: true) }
        // Once the closed panel has given the keyboard back.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { Pasting.pressCommandV() }
    }

    // MARK: Pasting

    /// The clip was copied but not pasted: says so for a moment, without taking the keyboard.
    private func showNotice(offersPasting: Bool) {
        let view = CopiedNotice(allow: offersPasting ? { [weak self] in self?.askForPermission() } : nil, onDone: { [weak self] in self?.notice?.close() })
        let notice = FloatingPanel(view, takesKeyboard: false)
        notice.onClose = { [weak self] in self?.notice = nil }
        self.notice = notice
        notice.show()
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
    #endif
}

/// Shows a view over all apps and spaces, full-screen ones included, without making Syncliko the active app: the one the
/// user works in stays in front. Shown once; every opening makes a new one, so nothing is left from the last time.
final class FloatingPanel: NSPanel {
    var onClose: () -> Void = {}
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

    override var canBecomeKey: Bool { takesKeyboard }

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
