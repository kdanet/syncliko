import Foundation
import SynclikoProtocol
import SynclikoTransport
import SystemConfiguration

/// Syncliko's folder in Application Support. History holds whatever was copied, passwords included, so only
/// this user may look inside.
enum PrivateFolder {
    static func make(_ path: String) -> URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(path, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // Folders made by versions before 0.4 were readable by other users of this Mac.
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        return dir
    }
}

/// Paired devices, persisted as JSON in Application Support.
struct DeviceStore {
    private let url: URL

    init(_ url: URL = PrivateFolder.make(AppEnvironment.folder).appendingPathComponent("devices.json")) { self.url = url }

    func load() -> [PairedDevice] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([PairedDevice].self, from: data)) ?? []
    }

    func save(_ devices: [PairedDevice]) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? encoder.encode(devices).write(to: url, options: .atomic)
    }
}

/// The files in the list, persisted as JSON in Application Support.
struct FileStore {
    private let url: URL

    init(url: URL = PrivateFolder.make(AppEnvironment.folder).appendingPathComponent("files.json")) { self.url = url }

    func load() -> [FileItem] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([FileItem].self, from: data)) ?? []
    }

    func save(_ items: [FileItem]) { try? JSONEncoder().encode(items).write(to: url, options: .atomic) }
}

enum LocalDevice {
    private static let key = "deviceId"

    static var id: String {
        if let existing = UserDefaults.standard.string(forKey: key) { return existing }
        let new = "mac-" + UUID().uuidString.lowercased()
        UserDefaults.standard.set(new, forKey: key)
        return new
    }

    /// The next `id` is a new one.
    static func forgetId() { UserDefaults.standard.removeObject(forKey: key) }

    /// The user-visible computer name ("Danil's MacBook Pro"). Fast, unlike `Host.current()`.
    static var name: String {
        (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? "Mac"
    }

    static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0"
    }
}

/// Recent clips, persisted across launches (Application Support/Syncliko/history), including clips
/// marked as sensitive. Contents live in one file per clip so the index stays small.
struct HistoryStore {
    private struct Entry: Codable {
        var header: ClipHeader
        var direction: HistoryItem.Direction
        var peerName: String?
        var date: Date
        /// Absent in files written before 0.4.
        var pinned: Bool?
    }

    /// Contents from this size on are memory-mapped from their file: thirty photos in history then cost
    /// address space, not RAM. The files are written once and never modified in place, so a mapping stays valid
    /// even after its file is deleted.
    private static let mappingThreshold = 64 * 1024

    private let dir: URL
    private var index: URL { dir.appendingPathComponent("index.json") }
    /// One serial writer, so saves land in order.
    private static let writer = DispatchQueue(label: "syncliko.history", qos: .utility)

    init() {
        dir = PrivateFolder.make(AppEnvironment.folder + "/history")
    }

    private static func safeName(_ id: String) -> String? {
        // Clip ids come from peers: never let one become a path.
        id.range(of: #"^[A-Za-z0-9_-]{1,64}$"#, options: .regularExpression) != nil ? id : nil
    }

    private static func read(_ url: URL, size: Int) -> Data? {
        try? Data(contentsOf: url, options: size >= mappingThreshold ? .alwaysMapped : [])
    }

    func load() -> [HistoryItem] {
        guard let data = try? Data(contentsOf: index),
              let entries = try? JSONDecoder().decode([Entry].self, from: data) else { return [] }
        return entries.compactMap { entry in
            guard let name = Self.safeName(entry.header.id),
                  let content = Self.read(dir.appendingPathComponent(name), size: entry.header.size),
                  content.count == entry.header.size else { return nil }
            return HistoryItem(clip: Clip(header: entry.header, content: content), direction: entry.direction, peerName: entry.peerName,
                               date: entry.date, pinned: entry.pinned ?? false)
        }
    }

    /// Writes the list in the background. `stored` then gets the big contents of newly written clips, mapped
    /// from their files, to replace the copies in memory.
    func save(_ items: [HistoryItem], stored: @escaping @MainActor @Sendable ([String: Data]) -> Void = { _ in }) {
        let dir = self.dir, index = self.index
        let snapshot = items
        Self.writer.async {
            var keep: Set<String> = ["index.json"]
            var entries: [Entry] = []
            var mapped: [String: Data] = [:]
            for item in snapshot {
                guard let name = Self.safeName(item.clip.id) else { continue }
                keep.insert(name)
                let file = dir.appendingPathComponent(name)
                if !FileManager.default.fileExists(atPath: file.path) {
                    do { try item.clip.content.write(to: file, options: .atomic) } catch { continue }
                    if item.clip.content.count >= Self.mappingThreshold { mapped[item.id] = Self.read(file, size: item.clip.content.count) }
                }
                entries.append(Entry(header: item.clip.header, direction: item.direction, peerName: item.peerName, date: item.date, pinned: item.pinned))
            }
            try? JSONEncoder().encode(entries).write(to: index, options: .atomic)
            let files = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
            for file in files where !keep.contains(file) { try? FileManager.default.removeItem(at: dir.appendingPathComponent(file)) }
            if !mapped.isEmpty {
                DispatchQueue.main.async { [mapped] in MainActor.assumeIsolated { stored(mapped) } }
            }
        }
    }

    /// Waits for pending writes (before the app quits).
    static func flush() { writer.sync {} }
}
