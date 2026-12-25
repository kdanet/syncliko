import AppKit
import SwiftUI
import SynclikoProtocol

/// Recent clips with search, pinning and undo. Shown in the menu, in the quick-paste panel and, for people who hide
/// the menu bar icon, in the Settings window.
struct RecentClips: View {
    enum Style {
        /// As tall as its content, up to a limit.
        case menu
        /// Fills the window.
        case window
        /// Quick paste: fills the panel, always ready to search, and one clip is always selected.
        case panel
    }

    @Environment(AppModel.self) private var model
    var style: Style = .menu
    /// How tall the list may get in the menu.
    var menuHeight: CGFloat = 330
    /// Takes the clicked clip instead of copying it.
    var onPick: ((HistoryItem) -> Void)?
    @State private var isSearching = false
    @State private var query = ""
    @State private var showsShortcuts = false
    /// The clip Return takes, moved with the arrow keys; nil is the first one.
    @State private var selectedID: HistoryItem.ID?
    /// Copied from the keyboard, to show the same check mark as after a click.
    @State private var confirmed: HistoryItem.ID?
    @FocusState private var searchFocused: Bool

    private var searchOpen: Bool { style == .panel || (isSearching && !model.history.isEmpty) }
    private var needle: String { searchOpen ? query.trimmingCharacters(in: .whitespacesAndNewlines) : "" }

    /// Pinned clips first, newest first within each group. A search never looks inside hidden clips: finding one
    /// by its text would give the text away.
    private var items: [HistoryItem] {
        let found = needle.isEmpty ? model.history : model.history.filter {
            !(model.hidesSecrets && $0.clip.header.sensitive) && $0.matches(needle)
        }
        return found.filter(\.pinned) + found.filter { !$0.pinned }
    }

    /// Where the selection is now. By id, so that a clip arriving meanwhile doesn't move it to another one.
    private var selection: Int { items.firstIndex { $0.id == selectedID } ?? 0 }

    var body: some View {
        VStack(alignment: .leading, spacing: style == .panel ? 0 : 2) {
            if style == .panel {
                panelSearchField
                Divider()
                content
                panelFooter
            } else {
                header
                if searchOpen { searchField }
                content
            }
        }
        .onModifierKeysChanged(mask: .command) { _, keys in showsShortcuts = keys.contains(.command) }
        .animation(.smooth(duration: 0.2), value: searchOpen)
        .onAppear { if style == .panel { selectedID = items.first?.id } }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 12) {
            HStack(spacing: -6) { // the title brings its own margins
                SectionTitle("Recent")
                if style == .menu, let shortcut = model.quickPaste.shortcut { shortcutHint(shortcut) }
            }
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

    /// Tells that the same list opens in any app; a click shows it.
    private func shortcutHint(_ shortcut: KeyShortcut) -> some View {
        Button {
            NSApp.keyWindow?.close() // the menu
            model.quickPaste.open()
        } label: {
            Text(shortcut.label).font(.caption).foregroundStyle(.tertiary).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Quick paste: press \(shortcut.label) in any app, pick a clip, and it’s pasted there")
        .accessibilityLabel("Quick paste")
        .accessibilityValue(shortcut.label)
    }

    private func toggleSearch() {
        if searchOpen { closeSearch() } else { isSearching = true }
    }

    private func moveSelection(_ step: Int) -> KeyPress.Result {
        guard !items.isEmpty else { return .ignored }
        selectedID = items[min(max(selection + step, 0), items.count - 1)].id
        return .handled
    }

    private func takeSelection() {
        guard items.indices.contains(selection) else { return }
        let item = items[selection]
        if let onPick { return onPick(item) }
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
        selectedID = nil
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
            queryField.font(.callout).onExitCommand(perform: closeSearch)
            clearButton
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(.quaternary.opacity(0.7), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .padding(.horizontal, 14)
        .padding(.bottom, 4)
        .transition(.opacity)
    }

    private var queryField: some View {
        TextField("Search clips", text: $query)
            .textFieldStyle(.plain)
            .focused($searchFocused)
            // Once the field is in the window: a focus asked for earlier is dropped.
            .onAppear { DispatchQueue.main.async { searchFocused = true } }
            .onSubmit(takeSelection)
            .onKeyPress(.downArrow) { moveSelection(1) }
            .onKeyPress(.upArrow) { moveSelection(-1) }
            .onChange(of: query) { selectedID = items.first?.id }
    }

    @ViewBuilder private var clearButton: some View {
        if !query.isEmpty {
            Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
        }
    }

    // MARK: Quick paste

    private var panelSearchField: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").font(.system(size: 17, weight: .medium)).foregroundStyle(.secondary).accessibilityHidden(true)
            queryField
                .font(.system(size: 18))
                // Esc clears the search first; the next one is for the panel, which closes.
                .onKeyPress(.escape) {
                    guard !query.isEmpty else { return .ignored }
                    query = ""
                    return .handled
                }
            clearButton
        }
        .padding(.horizontal, 16)
        .frame(height: 52)
    }

    /// Why some copies are missing, and Undo.
    @ViewBuilder private var panelFooter: some View {
        let gap = model.history.isEmpty ? nil : model.recentGap
        if gap != nil || !model.removedClips.isEmpty {
            Divider()
            HStack(spacing: 8) {
                if let gap { Text(gap.explanation).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                Spacer(minLength: 0)
                if let gap { GapButton(gap: gap) }
                if !model.removedClips.isEmpty {
                    Button("Undo") { withAnimation(.smooth) { model.undoRemoval() } }.keyboardShortcut("z", modifiers: .command)
                }
            }
            .font(.caption)
            .controlSize(.small)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
    }

    private var panelMessage: some View {
        VStack(spacing: 10) {
            Image(systemName: model.history.isEmpty ? "doc.on.clipboard" : "magnifyingglass")
                .font(.system(size: 22)).foregroundStyle(.tertiary).accessibilityHidden(true)
            Group {
                if !model.history.isEmpty {
                    Text("Nothing found")
                } else if let gap = model.recentGap {
                    Text(gap.explanation)
                    GapButton(gap: gap)
                } else {
                    Text("Copy something on any of your devices and it shows up here.")
                }
            }
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: List

    @ViewBuilder private var content: some View {
        if style == .panel, items.isEmpty {
            panelMessage
        } else if model.history.isEmpty {
            EmptyRow(icon: "doc.on.clipboard", text: model.historyLimit == 0
                ? "Recent is off. Copies still sync; they just aren’t kept here."
                : "Copy something on any of your devices and it shows up here.")
            if style == .window { Spacer(minLength: 0) }
        } else if items.isEmpty {
            EmptyRow(icon: "magnifyingglass", text: "Nothing found")
            if style == .window { Spacer(minLength: 0) }
        } else {
            switch style {
            case .menu: ScrollViewReader { scroll in FittingScrollView(maxHeight: menuHeight) { rows }.onChange(of: selection) { follow(scroll) } }
            case .window: ScrollViewReader { scroll in ScrollView { rows.padding(.bottom, 12) }.onChange(of: selection) { follow(scroll) } }
            case .panel: ScrollViewReader { scroll in ScrollView { rows.padding(.vertical, 6) }.onChange(of: selection) { follow(scroll) } }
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
                    ClipRow(item: item, now: context.date, number: index < 9 ? index + 1 : nil, showsNumber: showsShortcuts || style == .panel,
                            isSelected: index == selection && (style == .panel || !needle.isEmpty), isConfirmed: confirmed == item.id, onPick: onPick)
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
struct FittingScrollView<Content: View>: View {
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

/// One clip. A click copies it again (or pastes it, in quick paste); the other actions appear on hover, and VoiceOver
/// and the context menu always have them.
struct ClipRow: View {
    @Environment(AppModel.self) private var model
    let item: HistoryItem
    let now: Date
    /// ⌘1…⌘9 copies the first nine clips; the numbers show while ⌘ is held.
    let number: Int?
    let showsNumber: Bool
    let isSelected: Bool
    let isConfirmed: Bool
    /// Set in quick paste.
    let onPick: ((HistoryItem) -> Void)?
    /// What rows in quick paste are high: they have one line of text, so the panel's height follows from their number.
    static let pickHeight: CGFloat = 48
    @State private var hovering = false
    @State private var copied = false
    @State private var revealed = false
    @State private var thumbnail: NSImage?

    private var isSecret: Bool { item.clip.header.sensitive && model.hidesSecrets }
    private var isHidden: Bool { isSecret && !revealed }
    private var isPicking: Bool { onPick != nil }
    /// Quick paste always has a selected row, so there it's as clear as in a menu.
    private var isEmphasized: Bool { isSelected && isPicking }

    var body: some View {
        Button(action: copy) {
            HStack(alignment: .center, spacing: 10) {
                preview
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(isPicking ? .body : .callout)
                        .lineLimit(isPicking ? 1 : 2)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: 4) {
                        if item.pinned {
                            Image(systemName: "pin.fill").foregroundStyle(isEmphasized ? .white : .orange).accessibilityLabel("Pinned")
                        }
                        // Copied here and not sent anywhere: only the time.
                        if item.peerName != nil {
                            Image(systemName: item.direction == .received ? "arrow.down.left" : "arrow.up.right").accessibilityHidden(true)
                        }
                        Text(subtitle).lineLimit(1)
                    }
                    .font(isPicking ? .caption : .caption2)
                    .foregroundStyle(isEmphasized ? AnyShapeStyle(.white.opacity(0.85)) : AnyShapeStyle(.secondary))
                }
                if copied || isConfirmed {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .transition(.scale.combined(with: .opacity))
                        .accessibilityLabel("Copied")
                } else if showsNumber, let number {
                    Text("⌘\(number)").font(.caption).monospacedDigit().foregroundStyle(numberStyle).accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(height: isPicking ? Self.pickHeight : nil)
            .foregroundStyle(isEmphasized ? .white : .primary)
            .background(highlight, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .modifier(NumberShortcut(number: number))
        .overlay(alignment: .trailing) {
            if hovering, !copied, isPicking || !showsNumber { actions.padding(.trailing, 8) }
        }
        .onHover { hovering = $0 }
        .animation(.snappy(duration: 0.15), value: hovering)
        .animation(.bouncy, value: copied || isConfirmed)
        .help(tooltip)
        .contextMenu { menuActions }
        .accessibilityHint(isPicking ? "Paste" : "Copy again")
        .accessibilityAddTraits(isEmphasized ? .isSelected : [])
        .accessibilityActions { menuActions }
        .task(id: item.id) { await loadThumbnail() }
    }

    private var highlight: AnyShapeStyle {
        if isEmphasized { return AnyShapeStyle(Color.accentColor) }
        return hovering || isSelected ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear)
    }

    private var numberStyle: AnyShapeStyle {
        if isPicking, hovering { return AnyShapeStyle(.clear) } // the actions go there
        return isEmphasized ? AnyShapeStyle(.white.opacity(0.85)) : AnyShapeStyle(.tertiary)
    }

    private func copy() {
        if let onPick { return onPick(item) }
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
        Button(isPicking ? "Paste" : "Copy", action: copy)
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
        guard isHidden || item.clip.kind == .image else { return item.preview }
        return isPicking ? "" : String(localized: "Copy again")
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
struct IconAction: View {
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
