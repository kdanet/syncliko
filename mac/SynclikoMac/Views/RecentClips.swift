import AppKit
import SwiftUI
import SynclikoProtocol

/// Recent clips with search, pinning and undo. Shown in the menu and, for people who hide the menu bar icon,
/// in the Settings window.
struct RecentClips: View {
    enum Style {
        /// As tall as its content, up to a limit.
        case menu
        /// Fills the window.
        case window
    }

    @Environment(AppModel.self) private var model
    var style: Style = .menu
    @State private var isSearching = false
    @State private var query = ""
    @State private var showsShortcuts = false
    /// While searching: the clip Return copies, moved with the arrow keys.
    @State private var selection = 0
    /// Copied from the keyboard, to show the same check mark as after a click.
    @State private var confirmed: HistoryItem.ID?
    @FocusState private var searchFocused: Bool

    private var searchOpen: Bool { isSearching && !model.history.isEmpty }
    private var needle: String { searchOpen ? query.trimmingCharacters(in: .whitespacesAndNewlines) : "" }

    /// Pinned clips first, newest first within each group. A search never looks inside hidden clips: finding one
    /// by its text would give the text away.
    private var items: [HistoryItem] {
        let found = needle.isEmpty ? model.history : model.history.filter {
            !(model.hidesSecrets && $0.clip.header.sensitive) && $0.matches(needle)
        }
        return found.filter(\.pinned) + found.filter { !$0.pinned }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            header
            if searchOpen { searchField }
            content
        }
        .onModifierKeysChanged(mask: .command) { _, keys in showsShortcuts = keys.contains(.command) }
        .animation(.smooth(duration: 0.2), value: searchOpen)
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 12) {
            SectionTitle("Recent")
            Spacer(minLength: 0)
            Group {
                if !model.removedClips.isEmpty {
                    Button("Undo") { withAnimation(.smooth) { model.undoRemoval() } }
                        .foregroundStyle(.tint)
                        .keyboardShortcut("z", modifiers: .command)
                }
                if !model.history.isEmpty {
                    Button(action: toggleSearch) {
                        Image(systemName: "magnifyingglass").foregroundStyle(searchOpen ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                    }
                    .keyboardShortcut("f", modifiers: .command)
                    .help("Search (⌘F)")
                    .accessibilityLabel("Search")
                }
                if model.history.contains(where: { !$0.pinned }) {
                    Button("Clear") { withAnimation(.smooth) { model.clearHistory() } }
                        .foregroundStyle(.secondary)
                        .help("Clear everything except pinned clips")
                }
            }
            .buttonStyle(.plain)
            .font(.caption)
        }
        .padding(.trailing, 14)
    }

    private func toggleSearch() {
        if searchOpen { closeSearch() } else { isSearching = true }
    }

    private func moveSelection(_ step: Int) -> KeyPress.Result {
        guard !items.isEmpty else { return .ignored }
        selection = min(max(selection + step, 0), items.count - 1)
        return .handled
    }

    private func copySelection() {
        guard items.indices.contains(selection) else { return }
        let item = items[selection]
        model.restore(item)
        confirmed = item.id
        Task {
            try? await Task.sleep(for: .seconds(1.2))
            if confirmed == item.id { confirmed = nil }
        }
    }

    private func closeSearch() {
        isSearching = false
        query = ""
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
            TextField("Search clips", text: $query)
                .textFieldStyle(.plain)
                .font(.callout)
                .focused($searchFocused)
                // Once the field is in the window: a focus asked for earlier is dropped.
                .onAppear { DispatchQueue.main.async { searchFocused = true } }
                .onExitCommand(perform: closeSearch)
                .onSubmit(copySelection)
                .onKeyPress(.downArrow) { moveSelection(1) }
                .onKeyPress(.upArrow) { moveSelection(-1) }
                .onChange(of: query) { selection = 0 }
            if !query.isEmpty {
                Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(.quaternary.opacity(0.7), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .padding(.horizontal, 14)
        .padding(.bottom, 4)
        .transition(.opacity)
    }

    // MARK: List

    @ViewBuilder private var content: some View {
        if model.history.isEmpty {
            EmptyRow(icon: "doc.on.clipboard", text: model.historyLimit == 0
                ? "Recent is off. Copies still sync; they just aren’t kept here."
                : "Copy something on your Mac or phone and it shows up here.")
            if style == .window { Spacer(minLength: 0) }
        } else if items.isEmpty {
            EmptyRow(icon: "magnifyingglass", text: "Nothing found")
            if style == .window { Spacer(minLength: 0) }
        } else {
            switch style {
            case .menu: ScrollViewReader { scroll in FittingScrollView(maxHeight: 330) { rows }.onChange(of: selection) { follow(scroll) } }
            case .window: ScrollViewReader { scroll in ScrollView { rows.padding(.bottom, 12) }.onChange(of: selection) { follow(scroll) } }
            }
        }
    }

    private func follow(_ scroll: ScrollViewProxy) {
        if searchOpen, items.indices.contains(selection) { scroll.scrollTo(items[selection].id) }
    }

    private var rows: some View {
        // Refreshes "5 min ago" while the list is on screen, and only then.
        TimelineView(.periodic(from: .now, by: 30)) { context in
            VStack(spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    ClipRow(item: item, now: context.date, number: index < 9 ? index + 1 : nil, showsNumber: showsShortcuts,
                            isSelected: !needle.isEmpty && index == selection, isConfirmed: confirmed == item.id)
                        .transition(.asymmetric(insertion: .move(edge: .top).combined(with: .opacity), removal: .opacity))
                }
            }
            .padding(.horizontal, 6)
            .animation(.smooth(duration: 0.25), value: items)
        }
    }
}

/// Grows with its content up to a limit and scrolls past it (a bare ScrollView in a menu bar panel has no
/// height of its own and would collapse to nothing).
private struct FittingScrollView<Content: View>: View {
    let maxHeight: CGFloat
    @ViewBuilder let content: Content
    @State private var contentHeight: CGFloat = 0

    var body: some View {
        ScrollView {
            content.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
        }
        .frame(height: min(max(contentHeight, 44), maxHeight))
        .scrollBounceBehavior(.basedOnSize)
    }
}

private struct EmptyRow: View {
    let icon: String
    let text: LocalizedStringKey

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 13))
                .foregroundStyle(.tertiary)
                .frame(width: 26, height: 26)
                .accessibilityHidden(true)
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
    }
}

/// One clip. A click copies it again; the other actions appear on hover, and VoiceOver and the context menu
/// always have them.
private struct ClipRow: View {
    @Environment(AppModel.self) private var model
    let item: HistoryItem
    let now: Date
    /// ⌘1…⌘9 copies the first nine clips; the numbers show while ⌘ is held.
    let number: Int?
    let showsNumber: Bool
    let isSelected: Bool
    let isConfirmed: Bool
    @State private var hovering = false
    @State private var copied = false
    @State private var revealed = false
    @State private var thumbnail: NSImage?

    private var isSecret: Bool { item.clip.header.sensitive && model.hidesSecrets }
    private var isHidden: Bool { isSecret && !revealed }

    var body: some View {
        Button(action: copy) {
            HStack(alignment: .center, spacing: 10) {
                preview
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.callout)
                        .lineLimit(2)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: 4) {
                        if item.pinned { Image(systemName: "pin.fill").foregroundStyle(.orange).accessibilityLabel("Pinned") }
                        Image(systemName: item.direction == .received ? "arrow.down.left" : "arrow.up.right").accessibilityHidden(true)
                        Text(subtitle).lineLimit(1)
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }
                if copied || isConfirmed {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .transition(.scale.combined(with: .opacity))
                        .accessibilityLabel("Copied")
                } else if showsNumber, let number {
                    Text("⌘\(number)").font(.caption).monospacedDigit().foregroundStyle(.tertiary).accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(hovering || isSelected ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .modifier(NumberShortcut(number: number))
        .overlay(alignment: .trailing) {
            if hovering, !copied, !showsNumber { actions.padding(.trailing, 8) }
        }
        .onHover { hovering = $0 }
        .animation(.snappy(duration: 0.15), value: hovering)
        .animation(.bouncy, value: copied || isConfirmed)
        .help(tooltip)
        .contextMenu { menuActions }
        .accessibilityHint("Copy again")
        .accessibilityActions { menuActions }
        .task(id: item.id) { await loadThumbnail() }
    }

    private func copy() {
        model.restore(item)
        copied = true
        Task {
            try? await Task.sleep(for: .seconds(1.2))
            copied = false
        }
    }

    // MARK: Actions

    /// Over the end of the row, so its text doesn't reflow under the pointer.
    private var actions: some View {
        HStack(spacing: 2) {
            if isSecret { IconAction(revealed ? "Hide" : "Show", symbol: revealed ? "eye.slash" : "eye") { revealed.toggle() } }
            if canOpen { IconAction("Open", symbol: "arrow.up.forward.square") { model.open(item) } }
            IconAction(item.pinned ? "Unpin" : "Pin", symbol: item.pinned ? "pin.slash" : "pin") { withAnimation(.smooth) { model.togglePin(item) } }
            IconAction("Delete", symbol: "trash") { withAnimation(.smooth) { model.delete(item) } }
        }
        .padding(2)
        .background(.thickMaterial, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .transition(.opacity)
        .accessibilityHidden(true) // the same actions are on the row itself
    }

    @ViewBuilder private var menuActions: some View {
        Button("Copy", action: copy)
        if canOpen { Button("Open") { model.open(item) } }
        if isSecret { Button(revealed ? "Hide" : "Show") { revealed.toggle() } }
        Button(item.pinned ? "Unpin" : "Pin") { model.togglePin(item) }
        Button("Delete", role: .destructive) { withAnimation(.smooth) { model.delete(item) } }
    }

    private var canOpen: Bool { !isHidden && (item.link != nil || item.clip.kind == .image) }

    // MARK: Preview

    /// Thumbnails outlive the rows, which are rebuilt every time the menu opens.
    private static let thumbnails: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 120
        return cache
    }()

    private func loadThumbnail() async {
        guard item.clip.kind == .image, thumbnail == nil else { return }
        let key = item.id as NSString
        if let cached = Self.thumbnails.object(forKey: key) {
            thumbnail = cached
            return
        }
        let data = item.clip.content
        guard let image = await Task.detached(priority: .userInitiated, operation: { ImageTranscoder.thumbnail(data, maxPixelSize: 144) }).value else { return }
        let result = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        Self.thumbnails.setObject(result, forKey: key)
        thumbnail = result
    }

    @ViewBuilder private var preview: some View {
        if isHidden {
            icon("key.fill")
        } else {
            switch item.clip.kind {
            case .image:
                if let thumbnail {
                    Image(nsImage: thumbnail)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 36, height: 36)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .accessibilityHidden(true)
                } else {
                    icon("photo")
                }
            case .url: icon("link")
            case .text: icon(item.clip.header.sensitive ? "key.fill" : "text.alignleft")
            }
        }
    }

    private func icon(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(width: 36, height: 36)
            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .accessibilityHidden(true)
    }

    // MARK: Text

    private var title: String {
        if isHidden { return String(localized: "Password or code") }
        switch item.clip.kind {
        case .image:
            return String(localized: "Image · \(ByteCountFormatter.string(fromByteCount: Int64(item.clip.header.size), countStyle: .file))")
        case .url:
            return item.preview.hasPrefix("https://") ? String(item.preview.dropFirst(8)) : item.preview
        case .text:
            return item.preview.isEmpty ? String(localized: "Blank text") : item.preview
        }
    }

    private var tooltip: String {
        isHidden || item.clip.kind == .image ? String(localized: "Copy again") : item.preview
    }

    private var subtitle: String {
        let time = now.timeIntervalSince(item.date) < 60
            ? String(localized: "just now")
            : item.date.formatted(.relative(presentation: .named, unitsStyle: .abbreviated))
        if let peer = item.peerName {
            return item.direction == .received ? String(localized: "From \(peer) · \(time)") : String(localized: "To \(peer) · \(time)")
        }
        return time
    }
}

private struct NumberShortcut: ViewModifier {
    let number: Int?

    func body(content: Content) -> some View {
        if let number { content.keyboardShortcut(KeyEquivalent(Character("\(number)")), modifiers: .command) } else { content }
    }
}

/// A small borderless button with its own hover highlight.
private struct IconAction: View {
    let title: LocalizedStringKey
    let symbol: String
    let action: () -> Void
    @State private var hovering = false

    init(_ title: LocalizedStringKey, symbol: String, action: @escaping () -> Void) {
        self.title = title
        self.symbol = symbol
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(hovering ? .primary : .secondary)
                .frame(width: 24, height: 24)
                .background(hovering ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(title)
        .accessibilityLabel(title)
    }
}
