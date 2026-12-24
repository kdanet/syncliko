import Foundation
import SynclikoProtocol

/// A file to send to a paired device.
public struct OutgoingFile: Sendable, Identifiable {
    /// New for every attempt: a device remembers the files its user cancelled and won't take the same id again.
    public let id: String
    public let name: String
    public let mime: String
    public let url: URL
    /// The file was made only to be sent (a zipped folder), so it's removed however the transfer ends.
    public let deleteWhenDone: Bool

    public init(id: String = UUID().uuidString, name: String, mime: String, url: URL, deleteWhenDone: Bool = false) {
        self.id = id
        self.name = name
        self.mime = mime
        self.url = url
        self.deleteWhenDone = deleteWhenDone
    }
}

/// What the UI shows about a file on its way, in either direction.
public struct FileTransfer: Sendable, Equatable, Identifiable {
    public enum Direction: Sendable { case sending, receiving }

    public enum State: Sendable, Equatable {
        /// For its turn, for the device to connect or for the user there to resume syncing.
        case waiting
        case moving
        /// Received files: where it was saved.
        case finished(URL?)
        case failed(Failure)
    }

    public enum Failure: Error, Sendable, Equatable {
        /// On the other device. A transfer cancelled on this one just disappears.
        case cancelled
        /// On the receiving device.
        case noSpace
        /// The file was edited while it was being sent.
        case changed
        /// The file can't be opened: deleted, or macOS doesn't let us.
        case unreadable
        /// The other device has a version that takes no files.
        case unsupported
        case failed
    }

    public let id: String
    public let name: String
    public let mime: String
    /// Unknown for some files from Android until they have arrived.
    public var size: Int?
    /// What the receiving device has.
    public var bytes: Int
    public let direction: Direction
    public var state: State

    public init(id: String, name: String, mime: String, size: Int?, bytes: Int = 0, direction: Direction, state: State = .waiting) {
        self.id = id
        self.name = name
        self.mime = mime
        self.size = size
        self.bytes = bytes
        self.direction = direction
        self.state = state
    }
}

/// How received files are kept.
public struct FileHandling: Sendable {
    /// For unfinished files. Leftovers of an earlier run are removed from it.
    public var folder: URL
    /// Moves a complete file to where the user finds it and says where that is. The offer's name is safe to use as a file name.
    /// Runs on a background queue, one file at a time per device.
    public var store: @Sendable (URL, FileOffer) throws -> URL
    /// Different only in tests.
    var limits = FileLimits()

    public init(folder: URL, store: @escaping @Sendable (URL, FileOffer) throws -> URL) {
        self.folder = folder
        self.store = store
    }
}

struct FileLimits: Sendable {
    /// How long a peer that owes an answer may say nothing, with nothing getting sent either, before its connection is taken for dead.
    var silence: TimeInterval = 30
    /// How long the receiver may take to check a complete file and put it in its place.
    var commit: TimeInterval = 600
    /// How soon after a reconnect an unfinished file has to be offered again.
    var reoffer: TimeInterval = 30
    /// The least time between two reports of progress.
    var progressInterval: TimeInterval = 0.2
    /// Free space on the volume of a folder, or some of it if that's `enough`; nil if it can't be told.
    var freeSpace: @Sendable (_ folder: URL, _ enough: Int) -> Int? = { folder, enough in
        var folder = folder
        folder.removeAllCachedResourceValues()
        let free = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
        if let free, free >= enough { return free }
        // Counts what macOS can purge, too, which takes it a while to find out. It's 0 on volumes that don't support that.
        let purged = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
        return [purged.map { Int($0) }, free].compactMap(\.self).max()
    }
}
