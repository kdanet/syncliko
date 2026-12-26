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
    /// In quick paste: copies the clip and leaves pasting to the user.
    var onCopy: ((HistoryItem) -> Void)?
    /// In quick paste: what the held shortcut does.
    var keys: PanelKeys?
    @State private var isSearching = false
    @State private var query = ""
    @State private var showsShortcuts = false
    /// The clip Return takes, moved with the arrow keys; nil is the first one.
    @State private var selectedID: HistoryItem.ID?
    /// Copied from the keyboard, to show the same check mark as after a click.
    @State private var confirmed: HistoryItem.ID?
    @FocusState private var searchFocused: Bool
    /// Long texts that have the needle further down, with the words around it.
    @State private var deep = DeepSearch()
    /// The clip in the preview: the selected one, or the one the pointer went to after that.
    @State private var previewedID: HistoryItem.ID?
    @State private var pointer = NSEvent.mouseLocation

    private struct DeepSearch: Equatable {
        var needle = ""
        var excerpts: [HistoryItem.ID: String] = [:]
        var isDone = false
    }
    private struct DeepKey: Equatable { let needle: String, clips: [HistoryItem.ID] }

    private var searchOpen: Bool { style == .panel || (isSearching && !model.history.isEmpty) }
    private var needle: String { searchOpen ? query.trimmingCharacters(in: .whitespacesAndNewlines) : "" }

    /// Pinned clips first, newest first within each group. A search never looks inside hidden clips: finding one
    /// by its text would give the text away.
    private var items: [HistoryItem] {
        let found = needle.isEmpty ? model.history : model.history.filter {
            !isSecret($0) && ($0.matches(needle) || excerpt($0) != nil)
        }
        return found.filter(\.pinned) + found.filter { !$0.pinned }
    }

    private func isSecret(_ item: HistoryItem) -> Bool { model.hidesSecrets && item.clip.header.sensitive }
    private func excerpt(_ item: HistoryItem) -> String? { deep.needle == needle ? deep.excerpts[item.id] : nil }
    private var isLookingDeeper: Bool {
        !needle.isEmpty && !(deep.needle == needle && deep.isDone) && model.history.contains { $0.isLong && !isSecret($0) }
    }

    /// Where the selection is now. By id, so that a clip arriving meanwhile doesn't move it to another one.
    private var selection: Int { items.firstIndex { $0.id == selectedID } ?? 0 }

    var body: some View {
        Group {
            if style == .panel {
                HStack(spacing: 0) {
                    list.frame(width: QuickPasteView.listWidth)
                    if model.quickPaste.showsPreview {
                        Divider()
                        preview.frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .background { panelShortcuts }
                .onChange(of: keys?.count, initial: true) { keys?.take().forEach(follow) }
                .onChange(of: selectedID) { previewedID = selectedID }
            } else {
                list
            }
        }
        .task(id: DeepKey(needle: needle, clips: needle.isEmpty ? [] : model.history.map(\.id))) { await lookDeeper() }
    }

    private var list: some View {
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
        .onAppear { if style == .panel, selectedID == nil { selectedID = items.first?.id } }
    }

    /// Looks through the long texts in the background, the shorter ones first. What was found stays while more is looked at.
    private func lookDeeper() async {
        let needle = needle
        guard !needle.isEmpty else { return deep = DeepSearch() }
        let known = deep.needle == needle ? deep.excerpts : [:]
        deep = DeepSearch(needle: needle, excerpts: known)
        let clips = model.history.filter { $0.isLong && !isSecret($0) && !$0.matches(needle) && known[$0.id] == nil }.sorted { $0.clip.content.count < $1.clip.content.count }
        // Not for every letter of a word.
        if !clips.isEmpty { try? await Task.sleep(for: .milliseconds(120)) }
        for clip in clips {
            if Task.isCancelled { return }
            let content = clip.clip.content
            let excerpt = await Task.detached(priority: .userInitiated) { HistoryItem.excerpt(of: content, around: needle) }.value
            if Task.isCancelled { return }
            if let excerpt { deep.excerpts[clip.id] = excerpt }
        }
        if !Task.isCancelled { deep.isDone = true }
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
        pointer = NSEvent.mouseLocation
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

    // MARK: Keys in quick paste

    /// The shortcut pressed again while it's held goes down the list and starts over at the end; letting go picks.
    private func follow(_ key: PanelKeys.Key) {
        switch key {
        case .next:
            guard !items.isEmpty else { return }
            pointer = NSEvent.mouseLocation
            selectedID = items[(selection + 1) % items.count].id
        case .pick: takeSelection()
        }
    }

    /// A shortcut belongs to a button, and this one has no room on the panel. The same action is on every row for the pointer.
    private var panelShortcuts: some View {
        Button("Pin") { withSelection { model.togglePin($0) } }
            .keyboardShortcut("p", modifiers: .command)
            .opacity(0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private func withSelection(_ action: (HistoryItem) -> Void) {
        if items.indices.contains(selection) { withAnimation(.smooth) { action(items[selection]) } }
    }

    /// The next one takes its place, so several can go one after another.
    private func deleteSelection() {
        withSelection { item in
            let index = selection, rest = items.filter { $0.id != item.id }
            selectedID = rest.isEmpty ? nil : rest[min(index, rest.count - 1)].id
            model.delete(item)
        }
    }

    /// The pointer over a row shows that clip, but only once it moves: the panel may open or scroll under it.
    private func pointed(at item: HistoryItem) {
        let now = NSEvent.mouseLocation
        if now != pointer { (pointer, previewedID) = (now, item.id) }
    }

    @ViewBuilder private var preview: some View {
        if let item = items.first(where: { $0.id == previewedID }) ?? (items.indices.contains(selection) ? items[selection] : nil) {
            ClipPreview(item: item).id(item.id)
        } else {
            Color.clear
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
            .onKeyPress(keys: [.return], phases: .down) { press in
                guard let onCopy, press.modifiers.contains(.option), items.indices.contains(selection) else { return .ignored }
                onCopy(items[selection])
                return .handled
            }
            // Here, because a button never gets ⌘⌫: it would clear the search. Esc does that, too, and ⌘Z brings the clip back.
            .onKeyPress(phases: .down) { press in
                guard style == .panel, press.modifiers.contains(.command), ["\u{7F}", "\u{8}"].contains(press.key.character) else { return .ignored }
                deleteSelection()
                return .handled
            }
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
            Button { model.quickPaste.togglePreview() } label: {
                Image(systemName: "sidebar.right").font(.system(size: 14)).foregroundStyle(model.quickPaste.showsPreview ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            }
            .buttonStyle(.plain)
            .keyboardShortcut("y", modifiers: .command)
            .help("Preview (⌘Y)")
            .accessibilityLabel("Preview")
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
                    if isLookingDeeper { Text("Searching…") } else { Text("Nothing found") }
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
            EmptyRow(icon: "magnifyingglass", text: isLookingDeeper ? "Searching…" : "Nothing found")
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
                            isSelected: index == selection && (style == .panel || !needle.isEmpty), isConfirmed: confirmed == item.id, excerpt: excerpt(item), onPick: onPick, onCopy: onCopy)
                        .onHover { if $0, style == .panel { pointed(at: item) } }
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
    /// The words found by a search, if they aren't at the beginning.
    let excerpt: String?
    /// Set in quick paste.
    let onPick: ((HistoryItem) -> Void)?
    let onCopy: ((HistoryItem) -> Void)?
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
            IconAction(item.pinned ? "Unpin" : "Pin", symbol: item.pinned ? "pin.slash" : "pin", shortcut: isPicking ? "⌘P" : nil) { withAnimation(.smooth) { model.togglePin(item) } }
            IconAction("Delete", symbol: "trash", shortcut: isPicking ? "⌘⌫" : nil) { withAnimation(.smooth) { model.delete(item) } }
        }
        .padding(2)
        .background(.thickMaterial, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .transition(.opacity)
        .accessibilityHidden(true) // the same actions are on the row itself
    }

    @ViewBuilder private var menuActions: some View {
        Button(isPicking ? "Paste" : "Copy", action: copy)
        if let onCopy { Button("Copy Without Pasting (⌥↩)") { onCopy(item) } }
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
        if let excerpt { return excerpt }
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
    let shortcut: String?
    let action: () -> Void
    @State private var hovering = false

    init(_ title: LocalizedStringKey, symbol: String, shortcut: String? = nil, action: @escaping () -> Void) {
        self.title = title
        self.symbol = symbol
        self.shortcut = shortcut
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
        .help(shortcut.map { Text("\(Text(title)) (\($0))") } ?? Text(title))
        .accessibilityLabel(title)
    }
}
