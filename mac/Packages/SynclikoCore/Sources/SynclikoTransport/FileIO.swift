import CryptoKit
import Foundation
import SynclikoProtocol

/// A file being sent. It's opened once and stays open for the whole transfer, so it can be moved or deleted meanwhile.
/// Used on the reading queue.
final class FileSource: Sendable {
    let size: Int
    private let handle: FileHandle
    private let modified: [Int]

    init(_ url: URL) throws(FileTransfer.Failure) {
        // Non-blocking, because opening a named pipe would wait for its other end.
        let descriptor = open(url.path(percentEncoded: false), O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { throw .unreadable }
        handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        guard let status = Self.status(of: handle), status.st_mode & S_IFMT == S_IFREG else { throw .unreadable }
        size = Int(status.st_size)
        modified = Self.modified(status)
    }

    /// Whether the file is still what it was when it was opened: a mix of two versions is of no use to anyone.
    var isUnchanged: Bool {
        guard let status = Self.status(of: handle) else { return false }
        return Int(status.st_size) == size && Self.modified(status) == modified
    }

    func read(at offset: Int, count: Int) throws(FileTransfer.Failure) -> Data {
        let data: Data?
        do {
            try handle.seek(toOffset: UInt64(offset))
            data = try handle.read(upToCount: count)
        } catch {
            throw .unreadable
        }
        guard let data, data.count == count else { throw .changed }
        return data
    }

    private static func status(of handle: FileHandle) -> stat? {
        var status = stat()
        return fstat(handle.fileDescriptor, &status) == 0 ? status : nil
    }

    private static func modified(_ status: stat) -> [Int] { [status.st_mtimespec.tv_sec, status.st_mtimespec.tv_nsec] }
}

/// A file being received, kept out of sight until it's complete. Confined to the writing queue.
final class PartialFile: @unchecked Sendable {
    static let pathExtension = "part"

    private var url: URL
    private var handle: FileHandle?
    private var digest = SHA256()
    private(set) var written = 0

    init(in folder: URL) {
        url = folder.appending(path: "\(UUID().uuidString).\(Self.pathExtension)")
    }

    /// Creates the file unless it's there from an earlier connection.
    func open() throws {
        guard handle == nil else { return }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: url, options: .withoutOverwriting)
        handle = try FileHandle(forWritingTo: url)
    }

    func append(_ data: Data) throws {
        try handle?.write(contentsOf: data)
        digest.update(data: data)
        written += data.count
    }

    /// Checks the whole file and moves it to its place with `store`.
    func finish(sha256: String, store: (URL) throws -> URL) throws -> URL {
        try handle?.close()
        guard Data(digest.finalize()).hexString == sha256.lowercased() else { throw FileTransfer.Failure.failed }
        url = try store(url)
        return url
    }

    /// Deletes the file wherever it is by now: it may have been cancelled at the very moment it was put in its place.
    func remove() {
        try? handle?.close()
        try? FileManager.default.removeItem(at: url)
    }

    /// Removes what a crash or a restart left in `folder`.
    static func removeLeftovers(in folder: URL) {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension == pathExtension { try? FileManager.default.removeItem(at: file) }
    }
}

extension FileTransfer.Failure {
    /// Of an error from writing a received file.
    init(writing error: any Error) {
        switch error {
        case let failure as FileTransfer.Failure: self = failure
        case let error as CocoaError where error.code == .fileWriteOutOfSpace: self = .noSpace
        case let error as POSIXError where error.code == .ENOSPC: self = .noSpace
        default: self = .failed
        }
    }

    /// What the other device is told when a transfer fails here.
    var reason: FileCancel.Reason { self == .noSpace ? .noSpace : .failed }

    init(_ reason: FileCancel.Reason) {
        self = switch reason {
        case .cancelled: .cancelled
        case .noSpace: .noSpace
        case .failed: .failed
        }
    }
}
