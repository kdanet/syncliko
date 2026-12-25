import AppKit
import SynclikoProtocol
import UniformTypeIdentifiers

/// Watches NSPasteboard.general and writes incoming clips to it.
///
/// NSPasteboard has no change notifications, so we poll `changeCount` (cheap, and it never triggers
/// the macOS paste-privacy prompt). Contents are read only when the owner asks for them.
@MainActor
final class PasteboardBridge {
    nonisolated static let originType = NSPasteboard.PasteboardType("com.syncliko.origin")
    private nonisolated static let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")

    /// Types that password managers use to mark a copy as a secret (see nspasteboard.org). Such copies
    /// are synced like any other; the flag travels with them so the receiving side can mark them too.
    private nonisolated static let sensitiveTypes: Set<NSPasteboard.PasteboardType> = [
        concealedType,
        .init("com.agilebits.onepassword"),
    ]

    private let pasteboard = AppEnvironment.pasteboard
    private var lastChangeCount: Int
    private var timer: Timer?
    private let deviceId: String
    private let readQueue = DispatchQueue(label: "syncliko.pasteboard.read", qos: .userInitiated)
    /// The clip from Recent that is on the pasteboard now. Reading it back could give another one: a HEIC would become a JPEG.
    private var restored: (clip: Clip, changeCount: Int)?
    var onChange: (() -> Void)?

    init(deviceId: String) {
        self.deviceId = deviceId
        lastChangeCount = pasteboard.changeCount
    }

    var accessBehavior: NSPasteboard.AccessBehavior { pasteboard.accessBehavior }

    /// Whether what is there is marked as a secret. The types alone say so; macOS doesn't ask about looking at those.
    var isSecret: Bool { !Set(pasteboard.types ?? []).isDisjoint(with: Self.sensitiveTypes) }

    /// Starts watching from now on: whatever is on the pasteboard already is not reported.
    func start() {
        guard timer == nil else { return }
        lastChangeCount = pasteboard.changeCount
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        timer.tolerance = 0.2
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    var isWatching: Bool { timer != nil }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    /// For somebody who can't wait for the next look.
    func checkNow() { if isWatching { poll() } }

    private func poll() {
        let count = pasteboard.changeCount
        guard count != lastChangeCount else { return }
        lastChangeCount = count
        onChange?()
    }

    /// Reads the current pasteboard off the main thread (Universal Clipboard content is fetched over
    /// the network on access; big images are re-encoded) and calls back on the main actor. `isCurrent` is false
    /// if the pasteboard changed while an image was being converted. (If it changed earlier, there is no clip:
    /// it could mix the old copy's types with the new one's content.) `evenOurs`: also what Syncliko has put there itself.
    func read(evenOurs: Bool = false, _ completion: @escaping @MainActor (Clip?, _ isCurrent: Bool) -> Void) {
        let deviceId = self.deviceId
        let changeCount = pasteboard.changeCount
        if restored?.changeCount != changeCount { restored = nil }
        let restored = restored?.clip
        readQueue.async {
            let clip = if let restored {
                Clip.make(kind: restored.kind, mime: restored.header.mime, content: restored.content, origin: deviceId, sensitive: restored.header.sensitive)
            } else {
                Self.readClip(from: AppEnvironment.pasteboard, deviceId: deviceId, evenOurs: evenOurs) { AppEnvironment.pasteboard.changeCount == changeCount }
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { completion(clip, AppEnvironment.pasteboard.changeCount == changeCount) }
            }
        }
    }

    /// Internal rather than private for tests, which use a pasteboard of their own.
    /// `isUnchanged` is asked once the content is fetched, before converting it.
    nonisolated static func readClip(from pasteboard: NSPasteboard, deviceId: String, evenOurs: Bool = false, isUnchanged: () -> Bool = { true }) -> Clip? {
        guard let types = pasteboard.types, !types.isEmpty else { return nil }
        let typeSet = Set(types)
        if typeSet.contains(originType), !evenOurs { return nil } // we wrote it
        let sensitive = !typeSet.isDisjoint(with: sensitiveTypes)

        // Some apps copy a link only as a URL object, without a plain-text version.
        let text = pasteboard.string(forType: .string) ?? (typeSet.contains(.fileURL) ? nil : pasteboard.string(forType: .URL))
        let firstIsImage = types.first.map { imageTypes.contains($0) } ?? false

        // Office apps, Notes and browsers put image renditions next to copied text; text wins unless
        // the copy really is an image (an image type is the first, most faithful representation).
        if let text, !text.isEmpty, !firstIsImage, !typeSet.contains(.fileURL) {
            guard isUnchanged() else { return nil }
            return textClip(text, deviceId: deviceId, sensitive: sensitive)
        }
        // In the order the app offers them, best first, except TIFF: macOS itself adds one next to anything it can
        // convert, so it's the last resort.
        let offered = types.filter { imageTypes.contains($0) && $0 != .tiff } + (typeSet.contains(.tiff) ? [.tiff] : [])

        // Copied files: only images are supported for now (e.g. from Photos or Finder). The TIFF next to a file is
        // not its content: Finder adds the file's icon, and macOS offers that as a picture.
        if typeSet.contains(.fileURL) {
            for type in offered where type != .tiff {
                if let data = pasteboard.data(forType: type), isUnchanged(), let clip = imageClip(data, deviceId: deviceId, sensitive: sensitive) { return clip }
            }
            let files = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
            guard let url = files.first(where: { UTType(filenameExtension: $0.pathExtension)?.conforms(to: .image) == true }),
                  let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= maxImageFileSize,
                  let data = try? Data(contentsOf: url), isUnchanged() else { return nil }
            return imageClip(data, deviceId: deviceId, sensitive: sensitive)
        }
        for type in offered {
            if let data = pasteboard.data(forType: type), isUnchanged(), let clip = imageClip(data, deviceId: deviceId, sensitive: sensitive) { return clip }
        }
        if let text, !text.isEmpty, isUnchanged() { return textClip(text, deviceId: deviceId, sensitive: sensitive) }
        return nil
    }

    private nonisolated static func textClip(_ text: String, deviceId: String, sensitive: Bool) -> Clip? {
        guard text.utf8.count <= SynclikoProtocol.maxClipSize else { return nil } // the other side would refuse it
        return Clip.text(text, origin: deviceId, sensitive: sensitive)
    }

    /// Bigger image files aren't even opened: they couldn't be made to fit in a clip at a sensible quality.
    private nonisolated static let maxImageFileSize = 200 * 1_048_576

    private nonisolated static let imageTypes: Set<NSPasteboard.PasteboardType> =
        [.png, .init(UTType.jpeg.identifier), .init(UTType.heic.identifier), .tiff]

    private nonisolated static func imageClip(_ data: Data, deviceId: String, sensitive: Bool) -> Clip? {
        guard let image = ImageTranscoder.portable(data) else { return nil }
        return Clip.make(kind: .image, mime: image.mime, content: image.data, origin: deviceId, sensitive: sensitive)
    }

    /// Puts a clip received from another device on the pasteboard, tagged so we don't send it back.
    func write(_ clip: Clip) {
        guard let item = makeItem(clip, markOrigin: true) else { return }
        pasteboard.prepareForNewContents(with: [])
        pasteboard.writeObjects([item])
        lastChangeCount = pasteboard.changeCount
    }

    /// Puts a history entry back on the pasteboard as if the user copied it here,
    /// so the next poll picks it up and syncs it like any local copy.
    func restore(_ clip: Clip) {
        guard let item = makeItem(clip, markOrigin: false) else { return }
        restored = (clip, pasteboard.clearContents())
        pasteboard.writeObjects([item])
    }

    private func makeItem(_ clip: Clip, markOrigin: Bool) -> NSPasteboardItem? {
        let item = NSPasteboardItem()
        switch clip.kind {
        case .text, .url:
            guard let text = clip.text else { return nil }
            item.setString(text, forType: .string)
            if clip.kind == .url, let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                item.setString(url.absoluteString, forType: .URL)
            }
        case .image:
            let type: NSPasteboard.PasteboardType = switch clip.header.mime {
            case "image/png": .png
            case "image/jpeg": .init(UTType.jpeg.identifier)
            case "image/heic": .init(UTType.heic.identifier)
            default: .init(UTType(mimeType: clip.header.mime)?.identifier ?? UTType.data.identifier)
            }
            item.setData(clip.content, forType: type)
            // For apps that only understand TIFF, macOS converts it when they paste (public.tiff appears by itself).
        }
        if markOrigin { item.setString(clip.header.origin, forType: Self.originType) }
        if clip.header.sensitive { item.setString("", forType: Self.concealedType) }
        return item
    }
}
