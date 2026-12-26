import AppKit
import Carbon

/// A key with its modifiers, for the shortcut that works in every app.
struct KeyShortcut: Equatable {
    let keyCode: Int
    /// Only ⌃⌥⇧⌘: AppKit also flags function and arrow keys, which would make equal shortcuts differ.
    let modifiers: NSEvent.ModifierFlags

    init(keyCode: Int, modifiers: NSEvent.ModifierFlags) {
        self.keyCode = keyCode
        self.modifiers = modifiers.intersection([.control, .option, .shift, .command])
    }

    /// ⌃⌥ and the key that types V, which isn't in the same place on every keyboard. (Stays the same key until Syncliko
    /// quits, whatever layout comes next.)
    @MainActor static let standard = KeyShortcut(keyCode: KeyboardLayout.latin?.keyCode(typing: "v") ?? kVK_ANSI_V, modifiers: [.control, .option])

    // MARK: Saved form

    /// "6144-9": Carbon's modifier bits and the key code.
    init?(saved: String) {
        let parts = saved.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 2, (0..<128).contains(parts[1]) else { return nil }
        self.init(keyCode: parts[1], modifiers: NSEvent.ModifierFlags(Self.carbonFlags.filter { parts[0] & $0.carbon != 0 }.map(\.flag)))
    }

    var saved: String { "\(carbonModifiers)-\(keyCode)" }

    private static let carbonFlags: [(flag: NSEvent.ModifierFlags, carbon: Int)] =
        [(.control, controlKey), (.option, optionKey), (.shift, shiftKey), (.command, cmdKey)]

    var carbonModifiers: Int { Self.carbonFlags.reduce(0) { modifiers.contains($1.flag) ? $0 | $1.carbon : $0 } }

    // MARK: Text

    /// As menus show it, "⌃⌥V": with the Latin letter, also while a Cyrillic layout is on.
    @MainActor var label: String { label(in: .latin) }

    func label(in layout: KeyboardLayout?) -> String {
        Self.symbols(modifiers) + (Self.keyNames[keyCode] ?? layout?.character(for: keyCode)?.uppercased() ?? "#\(keyCode)")
    }

    /// The key without the modifiers: "V".
    @MainActor var keyLabel: String { String(label.dropFirst(Self.symbols(modifiers).count)) }

    static func symbols(_ modifiers: NSEvent.ModifierFlags) -> String {
        zip([.control, .option, .shift, .command], ["⌃", "⌥", "⇧", "⌘"]).filter { modifiers.contains($0.0) }.map(\.1).joined()
    }

    private static let functionKeys = [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12,
                                       kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20]

    /// Keys that type nothing to show.
    private static let keyNames: [Int: String] = [
        kVK_Space: String(localized: "Space"), kVK_Return: "↩", kVK_ANSI_KeypadEnter: "⌅", kVK_Tab: "⇥", kVK_Escape: "⎋",
        kVK_Delete: "⌫", kVK_ForwardDelete: "⌦", kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
        kVK_Home: "↖", kVK_End: "↘", kVK_PageUp: "⇞", kVK_PageDown: "⇟",
    ].merging(functionKeys.enumerated().map { ($1, "F\($0 + 1)") }) { name, _ in name }

    // MARK: Which ones are allowed

    enum Problem {
        /// Without ⌘ or ⌃ it's something people type.
        case needsCommandOrControl
        /// ⌘C, ⌘V and the like would stop working everywhere, and pasting itself presses ⌘V.
        case neededForEditing
    }

    func problem(in layout: KeyboardLayout?) -> Problem? {
        if Self.functionKeys.contains(keyCode) { return nil }
        if modifiers.isDisjoint(with: [.command, .control]) { return .needsCommandOrControl }
        if modifiers == .command, let character = layout?.character(for: keyCode, holding: .command), "xcvaz".contains(character) { return .neededForEditing }
        return nil
    }

    /// Whether macOS uses it for something of its own, such as Spotlight or switching input sources. (There is no way
    /// to ask about other apps.)
    @MainActor var isUsedByMacOS: Bool {
        var list: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&list) == noErr, let shortcuts = list?.takeRetainedValue() as? [[String: Any]] else { return false }
        return isEnabled(in: shortcuts)
    }

    /// `shortcuts` as CopySymbolicHotKeys lists them.
    func isEnabled(in shortcuts: [[String: Any]]) -> Bool {
        shortcuts.contains { shortcut in
            guard shortcut[kHISymbolicHotKeyEnabled as String] as? Bool == true,
                  let code = shortcut[kHISymbolicHotKeyCode as String] as? Int,
                  let flags = shortcut[kHISymbolicHotKeyModifiers as String] as? Int else { return false }
            return code == keyCode && flags & (controlKey | optionKey | shiftKey | cmdKey) == carbonModifiers
        }
    }
}

/// What the keys type in a keyboard layout.
struct KeyboardLayout {
    private let data: Data

    /// Nil for input methods, which have no layout of their own.
    init?(_ source: TISInputSource) {
        guard let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        data = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue() as Data
    }

    /// The one in use. (Under an input method: the layout beneath it.)
    @MainActor static var current: KeyboardLayout? { KeyboardLayout(TISCopyCurrentKeyboardLayoutInputSource().takeRetainedValue()) }
    /// The one in use, or the last used one with Latin letters.
    @MainActor static var latin: KeyboardLayout? { KeyboardLayout(TISCopyCurrentASCIICapableKeyboardLayoutInputSource().takeRetainedValue()) }

    func character(for keyCode: Int, holding modifiers: NSEvent.ModifierFlags = []) -> String? {
        var deadKeys: UInt32 = 0, length = 0
        var characters = [UniChar](repeating: 0, count: 4)
        let modifierBits = UInt32(KeyShortcut(keyCode: keyCode, modifiers: modifiers).carbonModifiers >> 8)
        let status = data.withUnsafeBytes { bytes in
            UCKeyTranslate(bytes.assumingMemoryBound(to: UCKeyboardLayout.self).baseAddress!, UInt16(keyCode), UInt16(kUCKeyActionDown), modifierBits,
                           UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysMask), &deadKeys, characters.count, &length, &characters)
        }
        let text = String(utf16CodeUnits: characters, count: length)
        guard status == noErr, let first = text.unicodeScalars.first, first.value > 0x20, first.value != 0x7F else { return nil }
        return text
    }

    func keyCode(typing character: String, holding modifiers: NSEvent.ModifierFlags = []) -> Int? {
        (0..<128).first { self.character(for: $0, holding: modifiers) == character }
    }
}

/// A shortcut that works in every app. Carbon's hot keys are the one way that needs no permission. Lives as long as the
/// app: the handler points at it.
@MainActor
final class HotKey {
    private let action: () -> Void
    private var registered: EventHotKeyRef?
    private var handler: EventHandlerRef?

    init(action: @escaping () -> Void) { self.action = action }

    /// Replaces the current shortcut; nil only removes it. False if macOS refuses the new one.
    func register(_ shortcut: KeyShortcut?) -> Bool {
        if let registered { UnregisterEventHotKey(registered) }
        registered = nil
        guard let shortcut else { return true }
        if handler == nil {
            var pressed = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, _, pointer in
                guard let pointer else { return OSStatus(eventNotHandledErr) }
                let hotKey = Unmanaged<HotKey>.fromOpaque(pointer).takeUnretainedValue()
                MainActor.assumeIsolated { hotKey.action() }
                return noErr
            }, 1, &pressed, Unmanaged.passUnretained(self).toOpaque(), &handler)
        }
        let id = EventHotKeyID(signature: 0x5359_4E43 /* SYNC */, id: 1)
        return RegisterEventHotKey(UInt32(shortcut.keyCode), UInt32(shortcut.carbonModifiers), id, GetApplicationEventTarget(), 0, &registered) == noErr
    }
}
