import Foundation

/// The place of the local API: a Unix socket in Syncliko's folder in Application Support.
public enum LocalSocket {
    public static let name = "syncliko.sock"
    public static let installedApp = "com.syncliko.mac"

    /// The app's folder in Application Support. A Debug build has another bundle id and shares nothing with the installed app.
    public static func folder(of bundleID: String?) -> String { bundleID == installedApp ? "Syncliko" : "Syncliko Debug" }

    public enum Failure: Error, Equatable {
        /// A Unix socket's path has at most 103 bytes.
        case pathTooLong
        /// Another Syncliko listens there.
        case inUse
        case system(String, Int32)
    }

    static func open(_ path: String) throws(Failure) -> (descriptor: Int32, address: sockaddr_un) {
        var address = sockaddr_un()
        let bytes = Array(path.utf8), room = MemoryLayout.size(ofValue: address.sun_path)
        guard bytes.count < room else { throw .pathTooLong }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw .system("socket", errno) }
        prepare(descriptor)
        return (descriptor, address)
    }

    /// Not for programs we start, and no signal when the other side has gone.
    static func prepare(_ descriptor: Int32) {
        var yes: Int32 = 1
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
    }

    static func with(_ address: inout sockaddr_un, _ call: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
        withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { call($0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
    }

    static func connect(_ path: String) throws(Failure) -> Int32 {
        var (descriptor, address) = try open(path)
        guard with(&address, { Darwin.connect(descriptor, $0, $1) }) == 0 else {
            let error = errno
            close(descriptor)
            throw .system("connect", error)
        }
        return descriptor
    }
}

/// One side of a conversation over the socket: lines in, lines out.
public final class LocalConnection: Sendable {
    /// Longer than any request or answer: a clip has at most 20 MB, a third more in base64.
    static let longestLine = 32 * 1_048_576

    private let queue = DispatchQueue(label: "syncliko.local", qos: .userInitiated)
    private let channel: DispatchIO
    private let lines: AsyncStream<Data>

    /// Takes over the descriptor.
    init(_ descriptor: Int32) {
        channel = DispatchIO(type: .stream, fileDescriptor: descriptor, queue: queue) { _ in Darwin.close(descriptor) }
        channel.setLimit(lowWater: 1)
        let (lines, line) = AsyncStream.makeStream(of: Data.self)
        self.lines = lines
        let splitter = Splitter()
        channel.read(offset: 0, length: .max, queue: queue) { [channel] isDone, data, _ in
            if let data, !data.isEmpty, !splitter.take(data, line) {
                channel.close(flags: .stop)
                return line.finish()
            }
            if isDone { line.finish() }
        }
    }

    deinit { channel.close(flags: .stop) }

    public static func connect(_ path: String) throws(LocalSocket.Failure) -> LocalConnection { LocalConnection(try LocalSocket.connect(path)) }

    /// The next line that isn't empty, without its end. Nil when the other side has hung up. Not for two tasks at a time.
    public func next() async -> Data? {
        var lines = lines.makeAsyncIterator()
        return await lines.next()
    }

    /// Returns when the line is on its way. False: nobody is there any more.
    @discardableResult
    @concurrent public func send(_ message: some Encodable & Sendable) async -> Bool {
        guard let line = try? LocalJSON.line(message) else { return false }
        return await withCheckedContinuation { continuation in
            channel.write(offset: 0, data: line.withUnsafeBytes { DispatchData(bytes: $0) }, queue: queue) { isDone, _, error in
                if isDone { continuation.resume(returning: error == 0) }
            }
        }
    }

    public func close() { channel.close(flags: .stop) }

    /// Cuts what comes into lines. Used on the connection's queue only.
    private final class Splitter: @unchecked Sendable {
        private var rest = Data()

        /// False if a line doesn't end.
        func take(_ data: DispatchData, _ line: AsyncStream<Data>.Continuation) -> Bool {
            var new = Data(data)[...]
            while let end = new.firstIndex(of: 0x0A) {
                rest.append(new[..<end])
                if !rest.isEmpty { line.yield(rest) }
                rest = Data()
                new = new[(end + 1)...]
            }
            rest.append(new)
            return rest.count <= LocalConnection.longestLine
        }
    }
}

/// Listens for the command line. The socket is for its owner alone: by its mode, by that of its folder, and by asking who is calling.
public final class LocalListener: Sendable {
    private let path: String
    private let file: ino_t
    private let source: any DispatchSourceRead

    /// The folder must be there and private. A socket left over by a Syncliko that crashed is replaced, one that is in use isn't.
    public init(_ path: String, onConnection: @escaping @Sendable (LocalConnection) -> Void) throws(LocalSocket.Failure) {
        if let other = try? LocalSocket.connect(path) {
            close(other)
            throw .inUse
        }
        unlink(path)
        var (descriptor, address) = try LocalSocket.open(path)
        var status = stat()
        guard LocalSocket.with(&address, { bind(descriptor, $0, $1) }) == 0, chmod(path, 0o600) == 0, lstat(path, &status) == 0,
              listen(descriptor, 16) == 0, fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0
        else {
            let error = errno
            close(descriptor)
            throw .system("listen", error)
        }
        (self.path, file) = (path, status.st_ino)
        source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: DispatchQueue(label: "syncliko.local.listener"))
        source.setEventHandler {
            while true {
                let caller = accept(descriptor, nil, nil)
                guard caller >= 0 else {
                    // With no descriptors left the caller stays in the queue, and we would be called again at once, for as long as that lasts.
                    if [EMFILE, ENFILE].contains(errno) { usleep(200_000) }
                    return
                }
                var user = uid_t.max, group = gid_t.max
                guard getpeereid(caller, &user, &group) == 0, user == getuid() else {
                    close(caller)
                    continue
                }
                LocalSocket.prepare(caller)
                onConnection(LocalConnection(caller))
            }
        }
        source.setCancelHandler { close(descriptor) }
        source.activate()
    }

    /// Takes the socket away, unless another Syncliko has put its own there in the meantime.
    public func stop() {
        var status = stat()
        if lstat(path, &status) == 0, status.st_ino == file { unlink(path) }
        source.cancel()
    }
}
