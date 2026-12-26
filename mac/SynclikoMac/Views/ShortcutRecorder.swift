import Carbon
import SwiftUI

/// "Quick paste" in Settings → General: its shortcut and the permission to paste.
struct QuickPasteSection: View {
    let quickPaste: QuickPaste

    var body: some View {
        Section {
            LabeledContent("Shortcut") { ShortcutRecorder(quickPaste: quickPaste) }
            if let warning { SettingsWarning(warning) }
            if quickPaste.isOn, !quickPaste.mayPaste {
                LabeledContent {
                    Button("Allow…", action: quickPaste.askForPermission)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Let Syncliko paste for you")
                        Text(Pasting.instructions()).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        } header: {
            Text("Quick paste")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text(quickPaste.mayPaste
                     ? "Shows Recent over any app. Pick a clip, and it’s pasted where you’re typing."
                     : "Shows Recent over any app. Pick a clip, then press ⌘V to paste it.")
                if let shortcut = quickPaste.shortcut, !shortcut.modifiers.isEmpty {
                    Text("Keep \(KeyShortcut.symbols(shortcut.modifiers)) down and press \(shortcut.keyLabel) again to go down the list. Let go to pick.")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .onAppear { quickPaste.refreshPermission() }
        // Back from System Settings.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in quickPaste.refreshPermission() }
    }

    private var warning: LocalizedStringKey? {
        if quickPaste.isRecording { return nil }
        if quickPaste.isRefused { return "macOS didn’t accept this shortcut. Choose another one." }
        if quickPaste.choice == .standard, quickPaste.isVoiceOverOn { return "⌃⌥ belongs to VoiceOver, so the usual ⌃⌥V is off. Choose another shortcut." }
        if quickPaste.shortcut?.isUsedByMacOS == true { return "macOS uses this shortcut for something else." }
        return nil
    }
}

struct SettingsWarning: View {
    let text: LocalizedStringKey
    init(_ text: LocalizedStringKey) { self.text = text }

    var body: some View {
        Label { Text(text) } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
            .font(.caption)
    }
}

/// Shows the shortcut; a click waits for a new one. Esc keeps the old one, Delete clears it.
private struct ShortcutRecorder: View {
    let quickPaste: QuickPaste
    /// ⌃⌥⇧⌘ held so far.
    @State private var held: NSEvent.ModifierFlags = []
    @State private var problem: KeyShortcut.Problem?
    @State private var monitor: Any?

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            HStack(spacing: 6) {
                Button(action: toggle) {
                    Text(title).foregroundStyle(quickPaste.isRecording ? .secondary : .primary).frame(minWidth: 110)
                }
                .help("Click, then press the new shortcut")
                if quickPaste.isOn, !quickPaste.isRecording {
                    Button { quickPaste.choose(nil) } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                        .buttonStyle(.plain)
                        .help("Turn quick paste off")
                        .accessibilityLabel("Turn quick paste off")
                }
            }
            if quickPaste.isRecording {
                Text(hint).font(.caption).foregroundStyle(problem == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red))
            }
        }
        .onDisappear(perform: stop)
        // Another window or app was clicked, or a system shortcut such as ⌘Space was pressed: it never gets here.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in stop() }
    }

    private var title: String {
        if quickPaste.isRecording { return held.isEmpty ? String(localized: "Press the keys…") : KeyShortcut.symbols(held) }
        return quickPaste.shortcut?.label ?? String(localized: "Off")
    }

    private var hint: LocalizedStringKey {
        switch problem {
        case .needsCommandOrControl: "Use ⌘ or ⌃ in it, or a function key"
        case .neededForEditing: "Apps need this one for editing"
        case nil: "Esc keeps the old one, Delete turns it off"
        }
    }

    private func toggle() {
        if quickPaste.isRecording { return stop() }
        quickPaste.isRecording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged, .leftMouseUp]) { event in
            MainActor.assumeIsolated { handle(event) } ? nil : event
        }
    }

    private func stop() {
        guard let monitor else { return }
        NSEvent.removeMonitor(monitor)
        self.monitor = nil
        held = []
        problem = nil
        quickPaste.isRecording = false
    }

    /// True if the event was for the recorder.
    private func handle(_ event: NSEvent) -> Bool {
        switch event.type {
        case .leftMouseUp:
            // A click anywhere ends it, after the button had its turn: a click on that one would start over.
            DispatchQueue.main.async(execute: stop)
            return false
        case .flagsChanged:
            held = event.modifierFlags.intersection([.control, .option, .shift, .command])
            return true
        default:
            guard !event.isARepeat else { return true }
            let shortcut = KeyShortcut(keyCode: Int(event.keyCode), modifiers: event.modifierFlags)
            switch (shortcut.keyCode, shortcut.modifiers) {
            case (kVK_Escape, []):
                stop()
            case (kVK_Delete, []), (kVK_ForwardDelete, []):
                quickPaste.choose(nil)
                stop()
            default:
                problem = shortcut.problem(in: .current)
                guard problem == nil else { return true }
                quickPaste.choose(shortcut)
                stop()
            }
            return true
        }
    }
}
