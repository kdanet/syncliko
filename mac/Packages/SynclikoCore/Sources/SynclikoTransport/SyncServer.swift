import Foundation
import Network
import Synchronization
import SynclikoProtocol

/// A device that completed pairing.
public struct PairedDevice: Codable, Sendable, Equatable, Identifiable, Hashable {
    public var id: String { fingerprintHex }
    public var fingerprintHex: String
    public var deviceId: String
    public var name: String
    public var platform: Platform
    public var pairedAt: Date
    /// When it was last connected; nil for devices saved before 0.4 that haven't connected since.
    public var lastSeen: Date?
    /// Its key in version 2 of the protocol, from when this Mac let it in there until it has come that way; then this pairing is over.
    public var netKey: String?

    public init(fingerprint: Data, deviceId: String, name: String, platform: Platform, pairedAt: Date = Date()) {
        self.fingerprintHex = fingerprint.hexString
        self.deviceId = deviceId
        self.name = name
        self.platform = platform
        self.pairedAt = pairedAt
    }
}

/// A pairing request waiting for the user's confirmation.
public struct PairingCandidate: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let request: PairRequest
    public let fingerprint: Data
    /// Six-digit code the phone shows too ([PairingCode]); the user compares them before accepting.
    public let code: String

    public init(id: UUID, request: PairRequest, fingerprint: Data, code: String) {
        self.id = id
        self.request = request
        self.fingerprint = fingerprint
        self.code = code
    }
}

public struct ConnectedPeer: Sendable, Equatable, Identifiable {
    public var id: String { fingerprint.hexString }
    public let fingerprint: Data
    public let hello: Hello
    public let address: String

    /// Connected through Tailscale (100.64.0.0/10 or its IPv6 range), not the local network.
    public var isTailscale: Bool { Self.isTailscale(address) }

    /// `address` as Network.framework prints endpoints: "100.101.1.2:5555", "fd7a:115c:a1e0::1.5555".
    static func isTailscale(_ address: String) -> Bool {
        if address.lowercased().drop(while: { $0 == "[" }).hasPrefix("fd7a:115c:a1e0:") { return true }
        // A dual-stack listener may report IPv4 peers as ::ffff:100.101.1.2.
        let host = address.replacingOccurrences(of: "::ffff:", with: "").prefix { $0 != ":" && $0 != "%" }
        let octets = host.split(separator: ".").compactMap { Int($0) }
        return octets.count >= 4 && octets[0] == 100 && (64...127).contains(octets[1])
    }
}

/// TLS listener the Android clients connect to (the Mac side of PROTOCOL.md).
public final class SyncServer: @unchecked Sendable {
    public struct Configuration: Sendable {
        public var identity: TLSIdentity
        public var hello: Hello
        public var preferredPort: UInt16
        /// Tried when another program holds `preferredPort`, before taking any free port; 0 for none.
        public var fallbackPort: UInt16
        public var bonjourName: String?
        /// Listens at this address only; nil for all.
        public var bind: String?
        /// How to keep received files; nil if this Mac neither takes nor sends any.
        public var files: FileHandling?

        public init(
            identity: TLSIdentity, hello: Hello, preferredPort: UInt16 = SynclikoProtocol.defaultPort, fallbackPort: UInt16 = 0,
            bonjourName: String? = nil, files: FileHandling? = nil
        ) {
            self.identity = identity
            self.hello = hello
            self.preferredPort = preferredPort
            self.fallbackPort = fallbackPort
            self.bonjourName = bonjourName
            self.files = files
        }
    }

    public enum Event: Sendable {
        case listening(port: UInt16)
        case listenerFailed(String)
        case peerConnected(ConnectedPeer)
        /// The peer said hello again: its name or paused state changed.
        case peerUpdated(ConnectedPeer)
        case peerDisconnected(fingerprint: Data)
        case clipReceived(Clip, from: ConnectedPeer)
        case requestLatest(from: ConnectedPeer)
        /// The peer confirmed it has the clip with this id.
        case clipDelivered(String, to: Data)
        /// A file to or from the device with this fingerprint started, moved on or ended.
        case file(FileTransfer, peer: Data)
        case pairingRequested(PairingCandidate)
        case pairingFinished(PairedDevice?, candidate: UUID?, reason: String?)
    }

    /// Where a device that this Mac let into its network finds it (docs/network).
    public struct NetworkInfo: Sendable, Equatable {
        public var key: Data
        public var port: UInt16
        public var net: String

        public init(key: Data, port: UInt16, net: String) { (self.key, self.port, self.net) = (key, port, net) }
    }

    private struct PairingWindow {
        var token: Data
        var expiresAt: Date
        var isOpen: Bool { Date() < expiresAt }
    }

    private enum SessionRole {
        case provisional
        case awaitingConfirmation(PairingCandidate)
        case trusted
        case authenticated(ConnectedPeer)
    }

    public let configuration: Configuration
    /// What we introduce ourselves with; changes when the user pauses syncing.
    private var hello: Hello
    private let queue = DispatchQueue(label: "syncliko.server")
    private var listener: NWListener?
    private var sessions: [UUID: (session: SyncSession, role: SessionRole)] = [:]
    private var trusted: Set<Data> = []
    /// What a device that knows version 2 of the protocol is told about it.
    private var networks: [Data: NetworkInfo] = [:]
    /// Files on their way to and from each paired device; they outlive its connections.
    private var fileTransfers: [Data: FileTransfers] = [:]
    /// Guarded by a mutex (not `queue`) so it can be opened from any thread, including event handlers.
    private let pairingState = Mutex<PairingWindow?>(nil)
    private var pairing: PairingWindow? {
        get { pairingState.withLock { $0 } }
        set { pairingState.withLock { $0 = newValue } }
    }
    private var endpointsProvider: @Sendable (UInt16) -> [Endpoint] = { _ in [] }
    private var stopped = false
    private let onEvent: @Sendable (Event) -> Void
    public private(set) var port: UInt16?

    public init(configuration: Configuration, onEvent: @escaping @Sendable (Event) -> Void) {
        self.configuration = configuration
        hello = configuration.hello
        if configuration.files != nil { hello.features = (hello.features ?? []) + [Feature.files] }
        self.onEvent = onEvent
    }

    // MARK: - Lifecycle

    public func start(trustedFingerprints: Set<Data>, endpoints: @escaping @Sendable (UInt16) -> [Endpoint] = { _ in [] }) {
        queue.async { [self] in
            trusted = trustedFingerprints
            endpointsProvider = endpoints
            if let files = configuration.files { PartialFile.removeLeftovers(in: files.folder) }
            portDeadline = Date().addingTimeInterval(Self.portPatience)
            startListener(port: configuration.preferredPort)
        }
    }

    public func stop() {
        queue.async { [self] in
            stopped = true
            listener?.cancel()
            listener = nil
            for entry in sessions.values { entry.session.close(reason: "server stopped") }
            sessions.removeAll()
            for files in fileTransfers.values { files.discard() }
            fileTransfers.removeAll()
        }
    }

    /// Replaces the list of paired devices. What was on its way to or from a removed one is dropped, without events about its files.
    public func setTrusted(_ fingerprints: Set<Data>) {
        queue.async { [self] in
            trusted = fingerprints
            networks = networks.filter { fingerprints.contains($0.key) }
            // Drop sessions of devices that were removed.
            for (id, entry) in sessions {
                let fp: Data? = switch entry.role {
                case .authenticated(let peer): peer.fingerprint
                case .trusted: entry.session.peerFingerprint
                default: nil
                }
                if let fp, !fingerprints.contains(fp) {
                    entry.session.close(after: .error(ProtocolErrorMessage(code: .unauthorized, message: "device removed")), reason: "device removed")
                    sessions[id] = nil
                }
            }
            for (fingerprint, files) in fileTransfers where !fingerprints.contains(fingerprint) {
                files.discard()
                fileTransfers[fingerprint] = nil
            }
        }
    }

    /// Says hello to a device again, with the way to the network it has been let into.
    public func setNetwork(_ info: NetworkInfo, for fingerprint: Data) {
        queue.async { [self] in
            guard trusted.contains(fingerprint), networks[fingerprint] != info else { return }
            networks[fingerprint] = info
            for entry in sessions.values where entry.session.peerFingerprint == fingerprint {
                switch entry.role {
                case .authenticated, .trusted: entry.session.send(.hello(hello(for: fingerprint)))
                default: break
                }
            }
        }
    }

    /// The device has come over to version 2, so its pairing here is over. Unlike one that was removed, it isn't told so.
    public func release(_ fingerprint: Data) {
        queue.async { [self] in
            trusted.remove(fingerprint)
            networks[fingerprint] = nil
            for (id, entry) in sessions where entry.session.peerFingerprint == fingerprint {
                if case .awaitingConfirmation = entry.role { continue }
                entry.session.close(reason: "moved to version 2")
                sessions[id] = nil
            }
            fileTransfers.removeValue(forKey: fingerprint)?.discard()
        }
    }

    private func hello(for fingerprint: Data?) -> Hello {
        var hello = hello
        if let info = fingerprint.flatMap({ networks[$0] }) { (hello.netKey, hello.netPort, hello.net) = (info.key.base64URLEncoded, Int(info.port), info.net) }
        return hello
    }

    /// Tells connected devices whether this Mac takes clips right now, so they don't report copies as sent.
    public func setPaused(_ paused: Bool) {
        queue.async { [self] in
            guard (hello.paused ?? false) != paused else { return }
            hello.paused = paused
            for entry in sessions.values {
                switch entry.role {
                // Trusted: got our first hello already and is about to answer it.
                case .authenticated, .trusted: entry.session.send(.hello(hello(for: entry.session.peerFingerprint)))
                default: break
                }
            }
            for files in fileTransfers.values { files.setPaused(paused) }
        }
    }

    // MARK: - Sync

    public func broadcast(_ clip: Clip) {
        guard clip.content.count <= SynclikoProtocol.maxClipSize else { return }
        queue.async { [self] in
            for entry in sessions.values {
                if case .authenticated(let peer) = entry.role, peer.hello.paused != true { entry.session.send(clip) }
            }
        }
    }

    public func send(_ clip: Clip, to fingerprint: Data) {
        guard clip.content.count <= SynclikoProtocol.maxClipSize else { return }
        queue.async { [self] in
            for entry in sessions.values {
                if case .authenticated(let peer) = entry.role, peer.fingerprint == fingerprint, peer.hello.paused != true { entry.session.send(clip) }
            }
        }
    }

    public func refreshEndpoints() {
        queue.async { [self] in
            guard let port else { return }
            let list = endpointsProvider(port)
            for entry in sessions.values {
                if case .authenticated = entry.role { entry.session.send(.endpoints(Endpoints(endpoints: list))) }
            }
        }
    }

    // MARK: - Files

    /// Queues a file for a paired device. It's sent as soon as the device is connected and the files before it are through;
    /// `Event.file` tells how it goes.
    public func sendFile(_ file: OutgoingFile, to fingerprint: Data) {
        queue.async { [self] in
            if let files = files(of: fingerprint) {
                files.send(file)
            } else {
                // The device was removed a moment ago.
                if file.deleteWhenDone { try? FileManager.default.removeItem(at: file.url) }
                var transfer = FileTransfer(id: file.id, name: file.name, mime: file.mime, size: nil, direction: .sending)
                transfer.state = .failed(.failed)
                onEvent(.file(transfer, peer: fingerprint))
            }
        }
    }

    /// Cancels a file on its way to or from a device. There are no more events about it, unless it was finished already.
    public func cancelFile(_ id: String, with fingerprint: Data) {
        queue.async { [self] in fileTransfers[fingerprint]?.cancel(id) }
    }

    private func files(of fingerprint: Data) -> FileTransfers? {
        guard let handling = configuration.files, trusted.contains(fingerprint) else { return nil }
        if let files = fileTransfers[fingerprint] { return files }
        let files = FileTransfers(queue: queue, handling: handling, isPaused: hello.paused == true) { [onEvent] in
            onEvent(.file($0, peer: fingerprint))
        }
        fileTransfers[fingerprint] = files
        return files
    }

    // MARK: - Pairing

    /// Opens a pairing window and returns the one-time token to embed in the QR code.
    public func openPairingWindow(duration: TimeInterval = 300) -> Data {
        var token = Data(count: 16)
        let status = token.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
        if status != errSecSuccess {
            var rng = SystemRandomNumberGenerator()
            token = Data((0..<16).map { _ in UInt8.random(in: .min ... .max, using: &rng) })
        }
        pairing = PairingWindow(token: token, expiresAt: Date().addingTimeInterval(duration))
        return token
    }

    public func closePairingWindow() {
        pairing = nil
    }

    /// Completes a pending pairing after the user confirmed or rejected it on the Mac.
    public func resolvePairing(_ candidateID: UUID, accept: Bool) {
        queue.async { [self] in
            guard let (sid, entry) = sessions.first(where: {
                if case .awaitingConfirmation(let c) = $0.value.role { return c.id == candidateID }
                return false
            }), case .awaitingConfirmation(let candidate) = entry.role else {
                // The phone hung up while the user was deciding; its `closed` event may already have been reported.
                onEvent(.pairingFinished(nil, candidate: candidateID, reason: "connection closed"))
                return
            }

            let me = hello
            if accept {
                trusted.insert(candidate.fingerprint)
                pairing = nil
                sessions[sid]?.role = .trusted
                entry.session.send(.pairResult(PairResult(accepted: true, deviceId: me.deviceId, deviceName: me.deviceName)))
                entry.session.send(.hello(me))
                entry.session.authorizeClips()
                let device = PairedDevice(fingerprint: candidate.fingerprint, deviceId: candidate.request.deviceId, name: candidate.request.deviceName, platform: candidate.request.platform)
                onEvent(.pairingFinished(device, candidate: candidate.id, reason: nil))
            } else {
                entry.session.close(after: .pairResult(PairResult(accepted: false, deviceId: me.deviceId, deviceName: me.deviceName, reason: "rejected")), reason: "pairing rejected")
                sessions[sid] = nil
                onEvent(.pairingFinished(nil, candidate: candidate.id, reason: "rejected"))
            }
        }
    }

    // MARK: - Private

    private func startListener(port: UInt16) {
        let tls: NWProtocolTLS.Options
        do {
            tls = try TLS.options(identity: configuration.identity, queue: queue) { [weak self] fingerprint in
                guard let self else { return false }
                // Called on `queue`. Unknown certificates are allowed only while pairing.
                return trusted.contains(fingerprint) || (pairing?.isOpen ?? false)
            }
        } catch {
            onEvent(.listenerFailed("\(error)"))
            return
        }
        let params = TLS.parameters(tls)
        params.allowLocalEndpointReuse = false
        let listener: NWListener
        do {
            if let bind = configuration.bind {
                params.requiredLocalEndpoint = .hostPort(host: .init(bind), port: NWEndpoint.Port(rawValue: port) ?? .any)
                listener = try NWListener(using: params)
            } else {
                listener = port == 0 ? try NWListener(using: params) : try NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!)
            }
        } catch {
            if port != 0 { startListener(port: nextPort(after: port)) } else { onEvent(.listenerFailed("\(error)")) }
            return
        }
        if let name = configuration.bonjourName {
            let txt = NWTXTRecord([
                "v": String(SynclikoProtocol.version),
                "id": configuration.hello.deviceId,
                "fp": String(configuration.identity.fingerprint.base64URLEncoded.prefix(16)),
            ])
            listener.service = NWListener.Service(name: name, type: SynclikoProtocol.bonjourType, txtRecord: txt)
        }
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.listenerRetry = 0
                self.port = listener?.port?.rawValue
                if let p = self.port { onEvent(.listening(port: p)) }
            case .failed(let error):
                listener?.cancel()
                self.listener = nil
                if port != 0, case .posix(.EADDRINUSE) = error {
                    // Another program on the port: take any free one. But after a restart the port may only be held
                    // by our own closed connections (TIME_WAIT, up to 30 s). Wait for it then: phones that reach
                    // this Mac over Tailscale have no Bonjour to learn a new port from.
                    if Date() < portDeadline, !Self.isPortServed(port) {
                        queue.asyncAfter(deadline: .now() + 1) { [weak self] in
                            guard let self, self.listener == nil, !stopped else { return }
                            startListener(port: port)
                        }
                    } else {
                        startListener(port: nextPort(after: port))
                    }
                } else {
                    onEvent(.listenerFailed("\(error)"))
                    scheduleListenerRestart()
                }
            case .waiting(let error):
                onEvent(.listenerFailed("waiting: \(error)"))
            default: break
            }
        }
        self.listener = listener
        listener.start(queue: queue)
    }

    private var listenerRetry = 0
    /// Until then a busy port is worth waiting for (see `startListener`).
    private var portDeadline = Date.distantPast
    private static let portPatience: TimeInterval = 35

    private func nextPort(after port: UInt16) -> UInt16 {
        port == configuration.preferredPort && configuration.fallbackPort != port ? configuration.fallbackPort : 0
    }

    /// Whether some program accepts connections on `port`, as opposed to closed connections lingering on it.
    private static func isPortServed(_ port: UInt16) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
        }
    }

    /// Restart a failed listener (mDNSResponder restarts, sleep/wake, network changes) with backoff.
    private func scheduleListenerRestart() {
        listenerRetry += 1
        let delay = min(30.0, pow(2.0, Double(listenerRetry - 1)))
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, listener == nil, !stopped else { return }
            startListener(port: port ?? configuration.preferredPort)
        }
    }

    /// Call after wake or a network change: brings the listener back if it died.
    public func restartIfNeeded() {
        queue.async { [self] in
            if listener == nil, !stopped { startListener(port: port ?? configuration.preferredPort) }
        }
    }

    private static let maxSessions = 16
    private static let maxUnauthenticated = 4

    private func accept(_ connection: NWConnection) {
        let unauthenticated = sessions.values.filter { if case .authenticated = $0.role { false } else { true } }.count
        if sessions.count >= Self.maxSessions || unauthenticated >= Self.maxUnauthenticated {
            // Make room by dropping the oldest connection that hasn't even finished TLS. Refusing newcomers
            // instead would let any host on the network lock the paired phone out with a few idle connections.
            guard let idle = sessions.values.map(\.session).filter({ $0.peerFingerprint == nil }).min(by: { $0.startedAt < $1.startedAt }) else {
                connection.cancel()
                return
            }
            sessions[idle.id] = nil
            idle.close(reason: "making room")
        }
        let session = SyncSession(connection: connection, queue: queue)
        sessions[session.id] = (session, .provisional)
        session.start { [weak self] session, event in self?.handle(event, from: session) }
    }

    /// Closes the session if it is still in `role`-like state after `seconds` (slow-loris guard).
    private func deadline(_ session: SyncSession, seconds: TimeInterval, unless done: @escaping @Sendable (SessionRole) -> Bool) {
        queue.asyncAfter(deadline: .now() + seconds) { [weak self, weak session] in
            guard let self, let session, let role = sessions[session.id]?.role, !done(role) else { return }
            session.close(reason: "timed out waiting for the peer")
        }
    }

    private func handle(_ event: SyncSession.Event, from session: SyncSession) {
        guard let role = sessions[session.id]?.role else { return }
        switch (event, role) {
        case (.secured(let fp), .provisional):
            if trusted.contains(fp) {
                sessions[session.id]?.role = .trusted
                session.send(.hello(hello(for: fp)))
                deadline(session, seconds: 15) {
                    switch $0 {
                    case .authenticated, .awaitingConfirmation: true
                    default: false
                    }
                }
            } else {
                // Unknown certificate (only possible while pairing): it must ask to pair promptly.
                deadline(session, seconds: 15) { if case .provisional = $0 { false } else { true } }
            }

        // A trusted device asks too: the phone was unpaired (or reset its settings) while this Mac still knew it.
        case (.pairRequest(let request), .provisional), (.pairRequest(let request), .trusted):
            guard let window = pairing, window.isOpen else {
                session.close(after: .error(ProtocolErrorMessage(code: .pairingClosed, message: "pairing window closed")), reason: "pairing closed")
                return
            }
            guard let token = Data(base64URLEncoded: request.token), token.constantTimeEquals(window.token),
                  let fp = session.peerFingerprint else {
                session.close(after: .error(ProtocolErrorMessage(code: .badToken, message: "invalid pairing token")), reason: "bad token")
                return
            }
            // The token is single-use and only one request can wait for the user at a time.
            pairing = nil
            let candidate = PairingCandidate(
                id: UUID(),
                request: request,
                fingerprint: fp,
                code: PairingCode.make(macFingerprint: configuration.identity.fingerprint, phoneFingerprint: fp)
            )
            sessions[session.id]?.role = .awaitingConfirmation(candidate)
            deadline(session, seconds: 120) { if case .awaitingConfirmation = $0 { false } else { true } }
            onEvent(.pairingRequested(candidate))

        case (.hello(let hello), .trusted):
            guard let fp = session.peerFingerprint, trusted.contains(fp) else {
                session.close(after: .error(ProtocolErrorMessage(code: .unauthorized, message: "device removed")), reason: "untrusted hello")
                return
            }
            session.authorizeClips()
            let peer = ConnectedPeer(fingerprint: fp, hello: hello, address: "\(session.remoteEndpoint)")
            // A device reconnecting replaces its older session.
            for (id, entry) in sessions where id != session.id {
                if case .authenticated(let old) = entry.role, old.fingerprint == fp {
                    entry.session.close(reason: "replaced")
                    sessions[id] = nil
                }
            }
            sessions[session.id]?.role = .authenticated(peer)
            if let port { session.send(.endpoints(Endpoints(endpoints: endpointsProvider(port)))) }
            onEvent(.peerConnected(peer))
            files(of: fp)?.attach(session, peer: hello)

        case (.hello(let hello), .authenticated(let peer)):
            let updated = ConnectedPeer(fingerprint: peer.fingerprint, hello: hello, address: peer.address)
            guard updated != peer else { return }
            sessions[session.id]?.role = .authenticated(updated)
            onEvent(.peerUpdated(updated))
            fileTransfers[peer.fingerprint]?.peerChanged(hello)

        case (.clip(let clip), .authenticated(let peer)):
            onEvent(.clipReceived(clip, from: peer))

        case (.requestLatest, .authenticated(let peer)):
            onEvent(.requestLatest(from: peer))

        case (.closed, _):
            sessions[session.id] = nil
            switch role {
            case .authenticated(let peer):
                onEvent(.peerDisconnected(fingerprint: peer.fingerprint))
                fileTransfers[peer.fingerprint]?.detach(session)
            case .awaitingConfirmation(let candidate): onEvent(.pairingFinished(nil, candidate: candidate.id, reason: "connection closed"))
            default: break
            }

        case (.ack(let id), .authenticated(let peer)):
            onEvent(.clipDelivered(id, to: peer.fingerprint))

        case (.file(let message), .authenticated(let peer)):
            fileTransfers[peer.fingerprint]?.receive(message, from: session)

        case (.ack, _), (.remoteError, _), (.endpoints, _), (.pairResult, _), (.secured, _), (.file, _):
            break

        default:
            // Anything else before authentication is a protocol violation.
            session.close(after: .error(ProtocolErrorMessage(code: .unauthorized, message: "not authenticated")), reason: "unauthorized frame")
        }
    }
}
