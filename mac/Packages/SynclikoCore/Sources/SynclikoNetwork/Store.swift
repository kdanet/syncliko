import Foundation

/// Where the networks and addresses are kept: the app decides. The data names the user's devices and shows who trusts whom, so it belongs in a
/// place only the user can read. `save` is called on the node's queue before anything is done about a change; it should be quick.
public protocol NetworkStore: Sendable {
    /// nil if nothing was ever saved.
    func load() throws -> Data?
    func save(_ data: Data) throws
}

/// A file only its owner can read.
public struct NetworkFileStore: NetworkStore {
    private let url: URL
    public init(_ url: URL) { self.url = url }

    public func load() throws -> Data? {
        do { return try Data(contentsOf: url) } catch CocoaError.fileReadNoSuchFile { return nil }
    }

    public func save(_ data: Data) throws {
        let folder = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // Private from its first moment, and never half written.
        let temporary = folder.appending(path: ".\(url.lastPathComponent).new")
        let descriptor = open(temporary.path(percentEncoded: false), O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
        guard rename(temporary.path(percentEncoded: false), url.path(percentEncoded: false)) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    }
}

/// What a device remembers besides its key. The same JSON as state.json of the reference.
struct SavedState: Codable {
    struct Network: Codable {
        var id: String
        /// Pairs of bytes and signature.
        var statements: [[String]]
    }

    /// What we know about a device besides the statements.
    struct Known: Codable, Equatable {
        @Field var name = ""
        @Field var os = ""
        @Field var endpoints: [Endpoint] = []
        @Field var seen: UInt64 = 0
        /// Nothing goes there or comes from there.
        @Field var off = false
        /// A network it let us into, but whose statements we haven't got yet.
        var promised: String?
    }

    /// Whose it is: without the key it was saved with, it is worth nothing.
    var owner: String?
    var name: String?
    var port: UInt16?
    @Field var highest: UInt64 = 0
    @Field var paused = false
    var networks: [Network] = []
    var devices: [String: Known] = [:]
}
