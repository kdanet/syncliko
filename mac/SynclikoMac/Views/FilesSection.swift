import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Files on their way and the latest ones that are through, above Recent in the menu and in Settings.
struct FilesSection: View {
    @Environment(AppModel.self) private var model
    /// Has a button to send files, for Settings; the menu has one among its actions. The section is always there then.
    var offersSending = false

    var body: some View {
        let files = model.files, unfinished = files.unfinished, through = files.items.filter { !$0.state.isUnfinished }
        if offersSending || !files.items.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 12) {
                    SectionTitle("Files")
                    Spacer(minLength: 0)
                    Group {
                        if unfinished.count > 1 { Button("Cancel All") { withAnimation(.smooth) { files.cancel(unfinished) } }.foregroundStyle(.secondary) }
                        if through.count > 1 { Button("Clear") { withAnimation(.smooth) { files.remove(through) } }.foregroundStyle(.secondary) }
                        if offersSending { Button("Send Files…") { FileSender.shared.chooseFiles() }.foregroundStyle(.tint) }
                    }
                    .buttonStyle(.plain)
                    .font(.caption)
                }
                .padding(.trailing, 14)
                if !files.items.isEmpty { FittingScrollView(maxHeight: 232) { rows } }
            }
            .padding(.bottom, 8)
            .onAppear { files.checkFiles() }
            // Back from Finder, where a file may have been moved.
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in files.checkFiles() }
        }
    }

    private var rows: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            LazyVStack(spacing: 0) { // there may be a thousand of them
                ForEach(model.files.items) { item in
                    FileRow(item: item, device: model.deviceStates.first { $0.id == item.deviceID }, now: context.date)
                        .transition(.asymmetric(insertion: .move(edge: .top).combined(with: .opacity), removal: .opacity))
                }
            }
            .padding(.horizontal, 6)
            .animation(.smooth(duration: 0.25), value: model.files.items.map(\.id))
        }
    }
}

/// One file. A click opens it. The other actions appear on hover, like those of a clip; only Cancel is always there.
private struct FileRow: View {
    @Environment(AppModel.self) private var model
    let item: FileItem
    /// Nil if it isn't paired any more.
    let device: DeviceState?
    let now: Date
    @State private var hovering = false

    private var files: FileCenter { model.files }
    private var isUnfinished: Bool { item.state.isUnfinished }
    private var isGone: Bool { !isUnfinished && files.gone.contains(item.id) }
    private var isThere: Bool { item.url != nil && !isGone }
    private var canSendAgain: Bool { item.isUnsent && isThere && device != nil }

    var body: some View {
        Group {
            if isThere { Button(action: open) { content }.buttonStyle(.plain) } else { content }
        }
        .overlay(alignment: .trailing) {
            if isUnfinished || hovering { actions.padding(.trailing, 8) }
        }
        .onHover { hovering = $0 }
        .animation(.snappy(duration: 0.15), value: hovering)
        .help(item.name)
        .contextMenu { menuActions }
        .accessibilityElement(children: .combine)
        .accessibilityActions { menuActions }
    }

    private var content: some View {
        HStack(spacing: 10) {
            Image(nsImage: icon)
                .resizable()
                .frame(width: 32, height: 32)
                .opacity(isGone ? 0.5 : 1)
                .frame(width: 36, height: 36)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name).font(.callout).lineLimit(1).truncationMode(.middle).foregroundStyle(isGone ? .secondary : .primary)
                if item.state == .moving { progress }
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    if item.problem != nil, !isGone {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityHidden(true)
                    } else {
                        Image(systemName: item.direction == .received ? "arrow.down.left" : "arrow.up.right").accessibilityHidden(true)
                    }
                    Text(caption)
                        .monospacedDigit()
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.trailing, item.state == .asking ? 52 : isUnfinished ? 26 : 0) // the buttons
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(hovering ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .contentShape(Rectangle())
    }

    @ViewBuilder private var progress: some View {
        if let size = item.size {
            ProgressView(value: size == 0 ? 1 : min(Double(item.bytes) / Double(size), 1)).progressViewStyle(.linear).controlSize(.small)
        } else {
            ProgressView().progressViewStyle(.linear).controlSize(.small)
        }
    }

    private var caption: String {
        if isGone { return String(localized: "Moved or deleted") }
        return item.caption(device: device, isNext: files.isNext(item), isPaused: model.isPaused, now: now)
    }

    private var icon: NSImage {
        let ext = (item.name as NSString).pathExtension, isFolder = item.url?.hasDirectoryPath == true && ext != "zip"
        return NSWorkspace.shared.icon(for: isFolder ? .folder : UTType(filenameExtension: ext) ?? .data)
    }

    // MARK: Actions

    private func open() {
        // There the user can let us read the file.
        if item.state == .offLimits { model.openPrivacySettings("Privacy_FilesAndFolders") } else { files.open(item) }
    }

    private func sendAgain() {
        if let device { withAnimation(.smooth) { files.sendAgain(item, to: device.device) } }
    }

    private var actions: some View {
        HStack(spacing: 2) {
            if item.state == .asking {
                IconAction("Accept", symbol: "checkmark") { files.accept(item) }
                IconAction("Decline", symbol: "xmark") { withAnimation(.smooth) { files.cancel([item]) } }
            } else if isUnfinished {
                IconAction("Cancel", symbol: "xmark") { withAnimation(.smooth) { files.cancel([item]) } }
            } else {
                if canSendAgain { IconAction("Send Again", symbol: "arrow.clockwise", action: sendAgain) }
                if isThere { IconAction("Show in Finder", symbol: "folder") { files.showInFinder(item) } }
                IconAction("Remove from List", symbol: "xmark") { withAnimation(.smooth) { files.remove([item]) } }
            }
        }
        .padding(isUnfinished ? 0 : 2)
        .background(isUnfinished ? AnyShapeStyle(.clear) : AnyShapeStyle(.thickMaterial), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .transition(.opacity)
        .accessibilityHidden(true) // the same actions are on the row itself
    }

    @ViewBuilder private var menuActions: some View {
        if isThere {
            Button("Open") { files.open(item) }
            Button("Show in Finder") { files.showInFinder(item) }
        }
        if canSendAgain { Button("Send Again", action: sendAgain) }
        if item.state == .asking {
            Button("Accept") { files.accept(item) }
            Button("Decline") { withAnimation(.smooth) { files.cancel([item]) } }
        } else if isUnfinished {
            Button("Cancel") { withAnimation(.smooth) { files.cancel([item]) } }
        } else {
            Button("Remove from List") { withAnimation(.smooth) { files.remove([item]) } }
        }
    }
}
