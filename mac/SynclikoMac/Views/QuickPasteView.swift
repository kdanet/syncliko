import SwiftUI

/// The quick-paste panel: Recent with a search field, over the app the user works in.
struct QuickPasteView: View {
    /// How many clips there are. The panel is as tall as they need when it opens and stays so: a window that grows and
    /// shrinks with every letter typed in the search is hard to read.
    let clips: Int
    let onPick: (HistoryItem) -> Void
    var onCopy: (HistoryItem) -> Void = { _ in }
    var keys: PanelKeys?
    @Environment(AppModel.self) private var model

    var body: some View {
        let size = Self.size(clips: clips, preview: model.quickPaste.showsPreview)
        RecentClips(style: .panel, onPick: onPick, onCopy: onCopy, keys: keys)
            .frame(width: size.width, height: size.height)
            .modifier(PanelEdge())
    }

    static let listWidth: CGFloat = 560

    /// The preview goes next to the list and needs some height of its own.
    static func size(clips: Int, preview: Bool) -> CGSize {
        let height = height(clips: clips)
        return preview ? CGSize(width: listWidth + 361, height: max(height, 380)) : CGSize(width: listWidth, height: height)
    }

    static func height(clips: Int) -> CGFloat {
        let rows = clips == 0 ? 4 : min(max(CGFloat(clips), 3), 7.5) // half a row shows that there are more
        return 53 + rows * ClipRow.pickHeight + 12
    }
}

/// After a pick that Syncliko couldn't paste itself.
struct CopiedNotice: View {
    /// Nil: nothing to allow.
    let allow: (() -> Void)?
    let onDone: () -> Void
    @State private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 20)).foregroundStyle(.green).accessibilityHidden(true)
                Text("Copied. Press ⌘V to paste").font(.title3)
            }
            .padding(.horizontal, 16)
            .frame(height: 52)
            if let allow {
                Divider()
                HStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Let Syncliko paste for you")
                        Text(Pasting.instructions()).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                    Button("Allow…", action: allow)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
        }
        .frame(width: allow == nil ? nil : 440)
        .fixedSize()
        .modifier(PanelEdge())
        .onHover { hovering = $0 }
        // Out of the way soon, but not while someone reads the offer or reaches for the button.
        .task(id: hovering) {
            guard !hovering else { return }
            try? await Task.sleep(for: .seconds(2.5))
            if !Task.isCancelled { onDone() }
        }
    }
}

/// A hairline around a floating panel: without it, a dark one disappears on a dark window.
private struct PanelEdge: ViewModifier {
    func body(content: Content) -> some View {
        content.overlay {
            RoundedRectangle(cornerRadius: FloatingPanel.cornerRadius, style: .continuous).strokeBorder(.separator).allowsHitTesting(false)
        }
    }
}

// MARK: Missing copies

/// Why Recent doesn't get everything copied on this Mac.
enum RecentGap {
    case off, noDevice, paused, noAccess

    var explanation: LocalizedStringKey {
        switch self {
        case .off: "Recent is off. Copies still sync; they just aren’t kept here."
        case .noDevice: "No device is paired, so new copies don’t show up here."
        case .paused: "Syncing is paused, so new copies don’t show up here."
        case .noAccess: "Allow clipboard access to find everything you copy on this Mac here."
        }
    }
}

extension AppModel {
    var recentGap: RecentGap? {
        if historyLimit == 0 { return .off }
        if devices.isEmpty { return .noDevice }
        if isPaused { return .paused }
        return pasteboardAccess == .alwaysAllow ? nil : .noAccess
    }
}

/// What to do about it.
struct GapButton: View {
    @Environment(AppModel.self) private var model
    let gap: RecentGap

    var body: some View {
        switch gap {
        case .off: Button("Settings…") { WindowPresenter.shared.showSettings(.general) }
        case .noDevice:
            Button("Add Device…") {
                model.beginPairing()
                WindowPresenter.shared.showPairing()
            }
        case .paused: Button("Resume") { model.isPaused = false }
        case .noAccess: Button("Open Settings", action: model.openPasteboardPrivacySettings)
        }
    }
}
