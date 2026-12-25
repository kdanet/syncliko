import Foundation
import Network
import SynclikoProtocol

/// Reference client (the role the Android app plays). Used by tests and `syncliko-probe`.
public final class SyncClient: @unchecked Sendable {
    public enum Mode: Sendable {
        case normal
        case pairing(token: Data)
    }

    public let identity: TLSIdentity
    public let queue = DispatchQueue(label: "syncliko.client")
    public private(set) var session: SyncSession?
    /// Nil if this client takes no files, like Syncliko before 0.5.
    private let files: FileTransfers?
    /// Confined to `queue`.
    private var hello: Hello
    /// The session on which the server said hello already. Confined to `queue`.
    private var greeted: UUID?

    public init(
        identity: TLSIdentity, hello: Hello, files: FileHandling? = nil, onFile: @escaping @Sendable (FileTransfer) -> Void = { _ in }
    ) {
        self.identity = identity
        self.hello = hello
        if let files {
            self.hello.features = (hello.features ?? []) + [Feature.files]
            self.files = FileTransfers(queue: queue, handling: files, isPaused: hello.paused == true, onChange: onFile)
            PartialFile.removeLeftovers(in: files.folder)
        } else {
            self.files = nil
        }
    }

    /// Connects to `host:port`, pinning the server certificate to `serverFingerprint`.
    /// In pairing mode the client sends `pairRequest` and the hello exchange starts after the server accepts.
    /// Files go on where the last connection left them; their messages aren't reported here, except by a client without `files`.
    public func connect(
        host: String,
        port: UInt16,
        serverFingerprint: Data,
        mode: Mode = .normal,
        onEvent: @escaping @Sendable (SyncSession.Event) -> Void
    ) throws {
        let tls = try TLS.options(identity: identity, queue: queue) { $0 == serverFingerprint }
        let connection = NWConnection(
            host: NWEndpoint.Host(host),
            port: NWEndpoint.Port(rawValue: port)!,
            using: TLS.parameters(tls)
        )
        let session = SyncSession(connection: connection, queue: queue)
        self.session = session
        session.start { [self] session, event in
            switch event {
            case .secured:
                switch mode {
                case .normal:
                    session.send(.hello(hello))
                case .pairing(let token):
                    session.send(.pairRequest(PairRequest(token: token.base64URLEncoded, deviceId: hello.deviceId, deviceName: hello.deviceName, platform: hello.platform)))
                }
            case .pairResult(let result) where result.accepted:
                session.send(.hello(hello))
            case .hello(let server):
                // The server is pinned, so once it greets us its clips are trusted.
                session.authorizeClips()
                if greeted == session.id {
                    files?.peerChanged(server)
                } else {
                    greeted = session.id
                    files?.attach(session, peer: server)
                }
            case .file(let message):
                if let files { return files.receive(message, from: session) }
            case .closed:
                files?.detach(session)
            default:
                break
            }
            onEvent(event)
        }
    }

    public func send(_ clip: Clip) { session?.send(clip) }
    public func requestLatest() { session?.send(.requestLatest) }
    public func close() { session?.close(reason: "client closed") }

    public func sendFile(_ file: OutgoingFile) { queue.async { [self] in files?.send(file) } }
    public func cancelFile(_ id: String) { queue.async { [self] in files?.cancel(id) } }

    /// Tells the server this client's key in version 2 of the protocol, now or with the next hello.
    public func setNetKey(_ key: Data) {
        queue.async { [self] in
            hello.netKey = key.base64URLEncoded
            if greeted == session?.id { session?.send(.hello(hello)) }
        }
    }

    public func setPaused(_ paused: Bool) {
        queue.async { [self] in
            hello.paused = paused
            session?.send(.hello(hello))
            files?.setPaused(paused)
        }
    }
}
