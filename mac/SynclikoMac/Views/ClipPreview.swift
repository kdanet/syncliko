import AppKit
import SwiftUI
import SynclikoProtocol

/// A clip in full next to the list in quick paste: the text with its lines, or the picture.
struct ClipPreview: View {
    @Environment(AppModel.self) private var model
    let item: HistoryItem
    @State private var revealed = false
    @State private var text: (shown: String, isAll: Bool)?
    @State private var image: (picture: NSImage, pixels: CGSize)?

    private var isHidden: Bool { item.clip.header.sensitive && model.hidesSecrets && !revealed }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Group {
                if isHidden { secret } else { content }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            Text(details)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
        }
        .task { await load() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Preview")
    }

    private var secret: some View {
        VStack(spacing: 10) {
            Image(systemName: "key.fill").font(.system(size: 22)).foregroundStyle(.tertiary).accessibilityHidden(true)
            Text("Password or code").foregroundStyle(.secondary)
            Button("Show") { revealed = true }
        }
    }

    @ViewBuilder private var content: some View {
        if let image {
            Image(nsImage: image.picture)
                .resizable()
                .aspectRatio(contentMode: .fit)
                // A small one isn't blown up.
                .frame(maxWidth: image.picture.size.width, maxHeight: image.picture.size.height)
                .padding(12)
                .accessibilityHidden(true)
        } else if let text {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text(verbatim: text.shown).frame(maxWidth: .infinity, alignment: .leading)
                    if !text.isAll { Text("Only the beginning is shown").font(.caption).foregroundStyle(.secondary) }
                }
                .padding(14)
            }
        } else {
            Color.clear
        }
    }

    private var details: String {
        let time = item.date.formatted(date: .abbreviated, time: .shortened)
        let origin = item.peerName.map { item.direction == .received ? String(localized: "From \($0) · \(time)") : String(localized: "To \($0) · \(time)") } ?? time
        let size = ByteCountFormatter.string(fromByteCount: Int64(item.clip.header.size), countStyle: .file)
        if let image { return origin + "\n\(Int(image.pixels.width)) × \(Int(image.pixels.height)) · \(size)" }
        // How long a password is stays hidden, too.
        if isHidden || item.clip.kind == .image { return origin }
        guard let text, text.isAll else { return origin + "\n" + size }
        return origin + "\n" + String(localized: "Characters: \(text.shown.count)")
    }

    private func load() async {
        let data = item.clip.content
        if item.clip.kind == .image {
            let loaded = await Task.detached(priority: .userInitiated) { ImageTranscoder.thumbnail(data, maxPixelSize: 720).map { ($0, ImageTranscoder.pixelSize(data)) } }.value
            guard let (picture, pixels) = loaded else { return }
            let own = CGSize(width: picture.width, height: picture.height)
            image = (NSImage(cgImage: picture, size: NSSize(width: own.width / 2, height: own.height / 2)), pixels ?? own)
        } else {
            text = Self.beginning(of: data)
        }
    }

    /// Laying out a text of megabytes would take seconds.
    static let limit = 10_000

    static func beginning(of content: Data) -> (shown: String, isAll: Bool) {
        // Characters have up to four bytes, and longer ones made of several are rare enough.
        let part = content.prefix(limit * 4), isWhole = part.count == content.count
        // A cut in the middle of a character decodes to U+FFFD at the end; drop it.
        var text = String(decoding: part, as: UTF8.self)
        if !isWhole { while text.last == "\u{FFFD}" { text.removeLast() } }
        let shown = text.prefix(limit)
        return (String(shown), isWhole && shown.endIndex == text.endIndex)
    }
}
