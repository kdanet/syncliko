import AppKit
import ApplicationServices
import Carbon

/// Pressing ⌘V for the user, the only way to paste into another app. It takes a permission that macOS lists under
/// Privacy & Security.
@MainActor
enum Pasting {
    /// Whether Syncliko may press keys in this app. Since macOS 27.3 the user can allow some apps only.
    static func isAllowed(in app: NSRunningApplication) -> Bool {
        let trusted = AXIsProcessTrusted()
        guard isGrantedPerApp(ProcessInfo.processInfo.operatingSystemVersion) else { return trusted }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.3) // the app may be busy, and this is the main thread
        var focused: CFTypeRef?
        return isAllowed(AXUIElementCopyAttributeValue(element, kAXFocusedUIElementAttribute as CFString, &focused), trusted: trusted)
    }

    /// What an app's answer to an accessibility question says about pressing keys in it.
    static func isAllowed(_ answer: AXError, trusted: Bool) -> Bool {
        switch answer {
        case .apiDisabled: false // not for this app
        case .cannotComplete: trusted // no answer in time
        default: true
        }
    }

    static func pressCommandV() {
        // Not always the V of a US keyboard, and some layouts change while ⌘ is held (Russian, "Dvorak – QWERTY ⌘").
        let key = KeyboardLayout.current?.keyCode(typing: "v", holding: .command) ?? kVK_ANSI_V
        let source = CGEventSource(stateID: .combinedSessionState)
        for isDown in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(key), keyDown: isDown)
            event?.flags = [.maskCommand, CGEventFlags(rawValue: UInt64(NX_DEVICELCMDKEYMASK))] // the left ⌘: some apps look for the key itself
            event?.post(tap: .cgSessionEventTap)
        }
    }

    /// Puts Syncliko on the list of apps to allow; macOS shows an alert of its own. Since 27.3 it does neither, and the
    /// user adds the app there.
    static func ask() {
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    // MARK: The permission's name

    static func isGrantedPerApp(_ version: OperatingSystemVersion) -> Bool {
        (version.majorVersion, version.minorVersion) >= (27, 3)
    }

    /// Where to allow it. Apple renamed the pane twice.
    static func pane(_ version: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion) -> String {
        if version.majorVersion < 27 { return String(localized: "Accessibility") }
        return isGrantedPerApp(version) ? String(localized: "System & App Protection Override") : String(localized: "Device Control and Data Access")
    }

    static func instructions(_ version: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion) -> String {
        isGrantedPerApp(version)
            ? String(localized: "Privacy & Security → \(pane(version)): click + and add Syncliko")
            : String(localized: "Privacy & Security → \(pane(version)): turn on Syncliko")
    }
}
