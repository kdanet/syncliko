import Foundation
import Network
import Synchronization

/// This device in its networks: finds and calls the others, compares statements, pairs, and passes clips and files. Commands in, events out.
///
/// The app has to
/// - call `sleep()` before the Mac sleeps (`NSWorkspace.willSleepNotification`) and wait for it, or others would wake it by calling;
/// - call `wake()` after it woke up (`didWakeNotification`) and when the network changed;
/// - put received clips on the clipboard and give its own copies to `copy`;
/// - keep the identity and give `Configuration.store` a safe place.
public actor NetworkNode {
    public struct Configuration: Sendable {
        public var identity: NetworkIdentity
        public var store: any NetworkStore
        public var name: String
        /// Free text; others choose a picture by it.
        public var os = "macos"
        /// Of the app.
        public var version: String
        /// Joins as a limited device unless the other side chooses otherwise.
        public var isHeadless = false
        /// nil: the port of last time, the usual one, or a free one. 0: a free one.
        public var port: UInt16?
        /// Listens at this address only; nil for all.
        public var bind: String?
        /// Announces this device with Bonjour and looks for others.
        public var discovers = true
        /// Where files go.
        public var received: URL
        /// Puts a complete file somewhere else, given its place and its name, and says where it is then. nil: it stays in `received`. Called in
        /// the background.
        public var keep: (@Sendable (URL, String) throws -> URL)?

        public init(identity: NetworkIdentity, store: any NetworkStore, name: String, version: String, received: URL) {
            (self.identity, self.store, self.name, self.version, self.received) = (identity, store, name, version, received)
        }
    }

    public enum Mode: String, Sendable {
        case auto
        /// Copies come only when asked for.
        case ask
        case paused
    }

    public enum Link: Sendable, Equatable {
        /// `overlay`: over Tailscale or the like, not the local network.
        case connected(overlay: Bool)
        case paused
        case away
    }

    public struct Device: Sendable, Equatable, Identifiable {
        public var id: DeviceKey { key }
        public let key: DeviceKey
        public let name: String
        public let os: String
        public let isLimited: Bool
        /// nil for the one that started the network.
        public let addedBy: String?
        public let link: Link
        public let seen: Date?
        /// Switched off here: nothing goes there or comes from there.
        public let isOff: Bool
        public let networks: [Hash]
        /// Has compared statements since the last change.
        public let isInformed: Bool
    }

    public struct Status: Sendable, Equatable {
        public let key: DeviceKey
        public let name: String
        public let port: UInt16
        public let mode: Mode
        public let networks: [Hash]
        public let isLimited: Bool
        public let devices: [Device]
        /// Let in once, now out because the device that added them is. Ask "Are these yours?", then `adopt`.
        public let orphans: [Device]
    }

    /// Whom to pair with.
    public enum Joining: Sendable, Equatable {
        /// The text of an invite.
        case invite(String)
        /// A device from `nearby`.
        case nearby(DeviceKey)
    }

    public enum Event: Sendable {
        /// Devices or their state changed.
        case changed
        /// `nearby` changed.
        case nearby
        /// Compare `digits` with the other screen, then `answer`. `devices` will share the clipboard, `limited` if it joins as such.
        case compare(digits: String, name: String, os: String, devices: Int, adds: Bool, limited: Bool)
        case paired(name: String)
        case pairingFailed(PairingFailure)
        /// Somebody else added a device to our network.
        case joined(name: String, by: String)
        /// This device was removed from a network.
        case removed(by: String)
        /// `apply`: it belongs on the clipboard; otherwise only in Recent.
        case clip(NetworkClip, from: String, apply: Bool)
        /// From a limited device: show it, don't apply it.
        case offered(NetworkClip, from: String)
        /// Received there, which isn't yet "on the clipboard".
        case delivered(id: String, to: String)
        /// A limited device asks for the clipboard: `give`.
        case asked(DeviceKey, name: String)
        case file(NetworkTransfer)
        /// A device's clock is off by this many ms.
        case wrongClock(name: String, by: Int64)
        /// Two machines use the same key.
        case cloned(name: String)
        /// The other device said no to `ask`.
        case refused(String)
        case failure(String)
    }

    public enum Failure: Error, Sendable, Equatable {
        /// This device may not do that here.
        case notAllowed
        /// The network can't take more changes. Only a new one helps: `startOver`.
        case networkFull
        /// The device is still in after its removal: `startOver`.
        case stillIn
        case noSuchDevice
        /// It was in this network before: ask, then `admit` it `again`.
        case wasRemoved
        case noPort

        init(_ refused: DeviceNetwork.Refused) { self = refused == .full ? .networkFull : .notAllowed }
    }

    // MARK: - State. All of it belongs to `queue`, on which connections and timers report, too.

    let queue = DispatchSerialQueue(label: "syncliko.network")
    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    var configuration: Configuration
    let signer: Signer
    public nonisolated let key: DeviceKey
    nonisolated let hub = Hub()

    public internal(set) var port: UInt16 = 0
    var listener: NWListener?
    var listenerRetry: (at: UInt64, wait: UInt64) = (0, 1_000)
    var browser: NWBrowser?
    var browserRetry: UInt64 = 0
    let instance = Discovery.instance()
    var timer: (any DispatchSourceTimer)?
    var isIdle = false
    var isStopped = false
    /// Set by `sleep`: nobody is called until the Mac wakes up, or a while later if it never slept.
    var asleepUntil: UInt64 = 0

    var networks: [DeviceNetwork] = []
    var known: [DeviceKey: SavedState.Known] = [:]
    var saved: Data?

    /// Random per start: shows others which hello is the newer one.
    let run = b64(randomData(9))
    var seq: UInt64 = 0
    var mode = Mode.auto
    /// Devices that share the clipboard through this one without being in a network: phones with version 1.
    var alongside = 0

    var conns: [Int: Conn] = [:]
    var nextConn = 1
    var arriving: [Int: Handshake] = [:]
    var nextArrival = 0
    var dials: [DeviceKey: Dial] = [:]
    var calls: [DeviceKey: [(run: String, seq: UInt64)]] = [:]
    var found: [String: Finding] = [:]
    var addresses: [String] = []
    var addressesChecked: UInt64 = 0

    var window: Window?
    var pairing: Int?
    var joining: Race?

    var order = ClipOrder()
    var held: Held?
    /// What may still be asked for, and in which networks.
    var kept: [(clip: NetworkClip, nets: [Hash])] = []
    var seen: [String] = []
    var fetch: Fetch?
    var asked: Set<DeviceKey> = []
    var files: [DeviceKey: Files] = [:]

    /// Automatic copies wait until then: after a long absence the others may know of a removal.
    var holdUntil: UInt64 = 0
    var lastContact: UInt64 = 0
    var lastTick = Clock.running
    /// Who has compared statements since the last change.
    var informed: Set<DeviceKey> = []

    /// A connection in the course of its life.
    final class Conn {
        enum Stage {
            /// They called; we wait for the first frame.
            case called
            case pairing
            /// Swapping statements.
            case syncing
            /// Statements are equal; waiting for the other hello.
            case greeting
            case up
        }

        let wire: Wire
        let peer: DeviceKey
        let spki: Data
        let isDialled: Bool
        let isOverlay: Bool
        /// Where we reached it.
        let endpoint: Endpoint?
        let opened = Clock.running
        var pinged = Clock.running
        /// When we asked for a sign of life, 0 if we didn't.
        var probed: UInt64 = 0
        var nets: [Hash]
        var stage: Stage
        var pairing: Pairing?
        /// Started for this pairing, and pointless if it fails.
        var started: Hash?
        var sync = Sync()
        /// The last one, while `up`.
        var hello = Hello()

        init(_ wire: Wire, _ secured: Secured, isDialled: Bool, nets: [Hash], stage: Stage) {
            (self.wire, peer, spki, self.isDialled, self.nets, self.stage) = (wire, secured.peer, secured.spki, isDialled, nets, stage)
            isOverlay = Addresses.isOverlay(secured.remote)
            endpoint = isDialled ? Addresses.endpoint(of: secured.remote) : nil
        }
    }

    struct Sync {
        /// What our summary said.
        var digests: [Hash: Hash] = [:]
        /// We have sent our statements and the first `netDone`.
        var isSent = false
        /// How often the peer said `netDone`.
        var got = 0
        /// Networks of which only our proof went out so far.
        var partial: [Hash] = []
        var inbox: [Statement] = []
        /// Bytes in all of them so far.
        var size = 0
        /// Statements we learnt elsewhere since; the peer gets them at the end.
        var late: Set<Hash> = []
    }

    struct Window {
        let how: PairingMethod
        let token: Data
        let until: UInt64
        var isUsed = false
    }

    struct Held {
        var clip: NetworkClip
        let nets: [Hash]
        let at: UInt64
        let isOwn: Bool
    }

    struct Fetch {
        let header: ClipHeader
        /// Its place in the order. What a limited device claims counts for nothing.
        let stamp: UInt64
        var conn: Int
        /// Others who announced it.
        var others: [Int] = []
        /// When it was copied.
        let at: UInt64
        /// When the last piece came.
        var heard: UInt64
        var data = Data()
    }

    struct Dial {
        var next: UInt64 = 0
        var wait: UInt64 = 0
        var isBusy = false
        /// It said goodbye: calling it could wake it.
        var isAsleep = false
        /// Asleep the last time we knew, and called this once because we slept ourselves.
        var isTrial = false
    }

    struct Finding {
        var found: Discovery.Found
        /// Known after the first connection.
        var key: DeviceKey?
        var tried: UInt64 = 0
    }

    /// Whom a call is for.
    enum Callee: Sendable {
        case member(DeviceKey)
        case found(String, [Hash])
        case pair(PairingMethod, Data?, DeviceKey)
    }

    // MARK: - Starting and stopping

    /// Starts this device: listens, and calls the others.
    public static func start(_ configuration: Configuration) async throws -> NetworkNode {
        let node = try NetworkNode(configuration)
        try await node.open()
        return node
    }

    private init(_ configuration: Configuration) throws {
        self.configuration = configuration
        signer = configuration.identity.signer
        key = signer.key
        guard let data = try configuration.store.load() else { return }
        let state = try JSONDecoder().decode(SavedState.self, from: data)
        // The key is new, for instance after moving to another Mac. Its networks know only the old one.
        if let owner = state.owner, owner != key.description { return }
        port = state.port ?? 0
        order = ClipOrder(highest: state.highest)
        mode = state.paused ? .paused : .auto
        networks = state.networks.compactMap { saved in
            guard let id = Hash(saved.id) else { return nil }
            var network = DeviceNetwork(id: id)
            _ = network.take(saved.statements.compactMap { pair in
                guard pair.count == 2, let bytes = unb64(pair[0]), let signature = unb64(pair[1]) else { return nil }
                return Statement(bytes: bytes, signature: signature)
            })
            return network.isEmpty ? nil : network
        }
        for (key, device) in state.devices { if let key = DeviceKey(key) { known[key] = device } }
        for net in known.values.compactMap({ $0.promised.flatMap { Hash($0) } }) where !networks.contains(where: { $0.id == net }) { networks.append(DeviceNetwork(id: net)) }
    }

    private func open() async throws {
        let wanted = configuration.port.map { [$0, 0] } ?? [port, NetworkProtocol.defaultPort, 0].filter { $0 != 0 } + [0]
        for candidate in wanted {
            guard let (listener, port) = await listen(candidate) else { continue }
            (self.listener, self.port) = (listener, port)
            break
        }
        guard listener != nil else { throw Failure.noPort }
        addresses = ownAddresses()
        browse()
        if let last = known.values.map(\.seen).max(), last != 0, Clock.wall.less(last) > Self.longAbsence { holdUntil = Clock.running + 3_000 }
        announce()
        save()
        hurry()
    }

    private static let longAbsence: UInt64 = 3_600_000

    /// Says goodbye and ends everything. The node can't be used any more.
    public func stop() async {
        guard !isStopped else { return }
        isStopped = true
        timer?.cancel()
        listener?.cancel()
        browser?.cancel()
        joining?.cancel()
        for handshake in arriving.values { handshake.cancel() }
        for conn in conns.values {
            conn.wire.send(.bye(Reason(reason: "quit")))
            conn.wire.close()
        }
        for key in files.keys {
            files[key]?.detached()
            files[key]?.discard()
        }
        conns = [:]
        try? await Task.sleep(for: .milliseconds(200))
        hub.finish()
    }

    // MARK: - Commands

    /// What happens from now on. Every call makes a stream of its own.
    public nonisolated func events() -> AsyncStream<Event> { hub.stream() }

    public func status() -> Status {
        func device(_ member: NetworkMember, _ nets: [Hash]) -> Device {
            let more = known[member.key] ?? .init()
            let link: Link = switch up(member.key) {
            case let conn? where conn.hello.mode == Mode.paused.rawValue: .paused
            case let conn?: .connected(overlay: conn.isOverlay)
            case nil: .away
            }
            return Device(
                key: member.key, name: name(of: member.key), os: more.os.isEmpty ? member.os : more.os, isLimited: member.role == .limited,
                addedBy: member.addedBy == member.key ? nil : name(of: member.addedBy), link: link,
                seen: more.seen == 0 ? nil : Date(timeIntervalSince1970: Double(more.seen) / 1000), isOff: more.off, networks: nets,
                isInformed: informed.contains(member.key)
            )
        }
        let members = members()
        return Status(
            key: key, name: myName, port: port, mode: mode, networks: myNetworks.map(\.id), isLimited: members[key]?.member.role == .limited,
            devices: members.filter { $0.key != key }.sorted { $0.key < $1.key }.map { device($0.value.member, $0.value.nets) },
            orphans: myNetworks.flatMap { network in network.orphans.map { device($0, [network.id]) } }
        )
    }

    /// The name others see.
    public func setName(_ name: String) {
        configuration.name = name
        greetAgain()
        announce()
        hub.send(.changed)
    }

    /// How many devices share the clipboard through this one without being in its network. Whoever adds a device is told of them, too.
    public func setAlongside(_ count: Int) { alongside = count }

    public func setMode(_ mode: Mode) {
        self.mode = mode
        if mode == .paused { fetch = nil }
        save()
        greetAgain()
        hub.send(.changed)
    }

    /// Switches a device off for this one only: nothing goes there or comes from there.
    public func setDevice(_ key: DeviceKey, on: Bool) {
        known[key, default: .init()].off = !on
        if on { dials[key] = nil } else { for conn in conns.values where conn.peer == key { drop(conn) } }
        changed()
    }

    /// Says goodbye, so that nobody wakes this Mac by calling it. Wait for it before letting the Mac sleep: it takes 0.2 s.
    public func sleep() async {
        asleepUntil = Clock.running + 60_000
        for conn in conns.values {
            conn.wire.send(.bye(Reason(reason: "sleep")))
            drop(conn)
        }
        try? await Task.sleep(for: .milliseconds(200))
    }

    /// The Mac woke up or its network changed.
    public func wake() {
        let now = Clock.running
        // Those who said goodbye before us may have woken up first, and they don't call us: we said goodbye, too. So each is called once.
        if asleepUntil != 0 || now.less(lastTick) > 30_000 {
            for key in dials.keys where dials[key]!.isAsleep {
                dials[key]!.isAsleep = false
                dials[key]!.isTrial = true
            }
        }
        lastTick = now
        asleepUntil = 0
        callSoon()
        // Dead connections look alive after sleeping: ask those that have been silent, and hang up unless they answer.
        for conn in conns.values where conn.stage == .up && now.less(conn.wire.heard) > 20_000 {
            conn.probed = now
            conn.wire.send(.ping(Ping(t: Clock.wall)))
        }
        // Nobody may have told us that we slept, so a connection counts only for as long as something came through it.
        let last = conns.values.filter { $0.stage == .up }.map(\.wire.heard).reduce(lastContact, max)
        if last != 0, now.less(last) > Self.longAbsence { holdUntil = now + 3_000 }
        if listener == nil { listenerRetry = (now, 1_000) }
        hurry()
    }

    // MARK: - Helpers

    /// Saves first: what isn't on the disk must not be acted on.
    func save() {
        let state = SavedState(
            owner: key.description, name: configuration.name, port: port, highest: order.highest, paused: mode == .paused,
            networks: networks.map { .init(id: $0.id.description, statements: $0.statements.map { [b64($0.bytes), b64($0.signature)] }) },
            devices: Dictionary(uniqueKeysWithValues: known.map { ($0.key.description, $0.value) })
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        do {
            let data = try encoder.encode(state)
            if data == saved { return }
            try configuration.store.save(data)
            saved = data
        } catch { hub.send(.failure("can't save: \(error.localizedDescription)")) }
    }

    func network(_ id: Hash) -> DeviceNetwork? { networks.first { $0.id == id } }
    func role(_ net: Hash, _ key: DeviceKey) -> DeviceRole? { network(net)?.role(key) }
    /// Networks this device belongs to.
    var myNetworks: [DeviceNetwork] { networks.filter { $0.role(key) != nil } }
    /// Devices that let us into a network whose statements we haven't got yet, because the connection broke right after the pairing.
    var promising: [DeviceKey] { known.filter { $0.value.promised != nil }.map(\.key) }
    func promised(_ other: DeviceKey) -> Hash? { known[other]?.promised.flatMap { Hash($0) } }
    /// Networks both we and `other` belong to.
    func shared(_ other: DeviceKey) -> [Hash] { myNetworks.filter { $0.role(other) != nil }.map(\.id) }

    func members() -> [DeviceKey: (member: NetworkMember, nets: [Hash])] {
        var out: [DeviceKey: (member: NetworkMember, nets: [Hash])] = [:]
        for network in myNetworks {
            for (key, member) in network.members {
                let old = out[key]
                out[key] = (old.map { $0.member.role >= member.role ? $0.member : member } ?? member, (old?.nets ?? []) + [network.id])
            }
        }
        return out
    }

    var myName: String { cleanName(configuration.name) }

    func name(of other: DeviceKey) -> String {
        if other == key { return myName }
        if let name = known[other]?.name, !name.isEmpty { return name }
        return networks.lazy.compactMap { $0.name(other) }.first ?? other.short
    }

    func isOff(_ key: DeviceKey) -> Bool { known[key]?.off ?? false }
    func isLimited(_ key: DeviceKey) -> Bool { shared(key).allSatisfy { role($0, key) != .full } }
    func up(_ key: DeviceKey) -> Conn? { conns.values.first { $0.peer == key && $0.stage == .up } }
    /// Runs `body` on the files of a device, with its connection if there is one.
    func withFiles<T>(_ key: DeviceKey, _ body: (inout Files, Wire?) -> T) -> T {
        let wire = up(key)?.wire
        if files[key] == nil {
            files[key] = Files(peer: key, folder: configuration.received, keep: configuration.keep, tell: { [hub] in hub.send(.file($0)) }, report: { [weak self, queue] transfer in
                queue.async { [weak self] in self?.assumeIsolated { $0.reported(transfer) } }
            })
        }
        return body(&files[key]!, wire)
    }

    private func reported(_ transfer: NetworkTransfer) {
        guard files[transfer.peer]?.isActive(transfer.id) == true else { return }
        hub.send(.file(transfer))
        if transfer.isOver { withFiles(transfer.peer) { $0.ended(transfer, $1) } }
    }

    // MARK: - Files

    /// Sends a file, after others on their way there. Returns the id its events carry. The device may be away: it gets it later.
    /// `id` and `name` are for apps that have shown the file already or send it under another name.
    @discardableResult
    public func sendFile(_ url: URL, to key: DeviceKey, id: String? = nil, name: String? = nil) throws(Failure) -> String {
        guard !shared(key).isEmpty, key != self.key else { throw .noSuchDevice }
        return withFiles(key) { $0.send(url, id, name, $1) }
    }

    public func cancelFile(_ id: String) { for key in Array(files.keys) { withFiles(key) { $0.cancel(id, $1) } } }
    public func allowFile(_ id: String) { for key in Array(files.keys) { withFiles(key) { $0.allow(id, $1) } } }
}

/// Passes events to everybody who listens.
final class Hub: Sendable {
    private let listeners = Mutex<(next: Int, streams: [Int: AsyncStream<NetworkNode.Event>.Continuation], isOver: Bool)>((0, [:], false))

    func stream() -> AsyncStream<NetworkNode.Event> {
        let (stream, continuation) = AsyncStream.makeStream(of: NetworkNode.Event.self, bufferingPolicy: .bufferingNewest(1024))
        let id: Int? = listeners.withLock {
            guard !$0.isOver else { return nil }
            $0.next += 1
            $0.streams[$0.next] = continuation
            return $0.next
        }
        guard let id else {
            continuation.finish()
            return stream
        }
        continuation.onTermination = { [weak self] _ in self?.listeners.withLock { _ = $0.streams.removeValue(forKey: id) } }
        return stream
    }

    func send(_ event: NetworkNode.Event) { for stream in listeners.withLock({ Array($0.streams.values) }) { stream.yield(event) } }

    func finish() {
        let streams = listeners.withLock {
            $0.isOver = true
            defer { $0.streams = [:] }
            return Array($0.streams.values)
        }
        for stream in streams { stream.finish() }
    }
}

/// Text, a link or an image that was copied on one of the devices.
public struct NetworkClip: Sendable, Equatable, Identifiable {
    var header: ClipHeader
    public let content: Data

    public var id: String { header.id }
    /// `text`, `url` or `image`.
    public var kind: String { header.kind }
    public var mime: String { header.mime }
    /// A password or the like: hide it in lists.
    public var isSensitive: Bool { header.sensitive }
    public var createdAt: Date { Date(timeIntervalSince1970: Double(header.createdAt) / 1000) }
    /// Where it was copied.
    public var origin: DeviceKey? { DeviceKey(header.origin) }
    public var text: String? { kind == "image" ? nil : String(data: content, encoding: .utf8) }

    /// For recognising our own clip when another clipboard bridge brings it back slightly changed: compare this instead of the content.
    public var echo: Hash {
        guard kind != "image", let text else { return .of(content) }
        let wire = wireText(text).utf8
        return .of(Data(wire.prefix(upTo: wire.lastIndex { $0 != 0x0A }.map(wire.index(after:)) ?? wire.startIndex)))
    }

    init(header: ClipHeader, content: Data) { (self.header, self.content) = (header, content) }

    private init(kind: String, mime: String, content: Data, isSensitive: Bool, createdAt: Date) {
        header = ClipHeader(
            createdAt: Int64(createdAt.timeIntervalSince1970 * 1000), id: b64(randomData(16)), kind: kind, mime: mime, origin: "",
            sensitive: isSensitive, sha256: hex(Hash.of(content).data), size: UInt64(content.count)
        )
        self.content = content
    }

    public static func text(_ text: String, isSensitive: Bool = false, createdAt: Date = Date()) -> NetworkClip {
        let isLink = isLink(text)
        return NetworkClip(
            kind: isLink ? "url" : "text", mime: isLink ? "text/uri-list" : "text/plain;charset=utf-8", content: Data(wireText(text).utf8),
            isSensitive: isSensitive, createdAt: createdAt
        )
    }

    /// PNG or JPEG: not every system shows other kinds.
    public static func image(_ data: Data, mime: String, isSensitive: Bool = false, createdAt: Date = Date()) -> NetworkClip {
        NetworkClip(kind: "image", mime: mime, content: data, isSensitive: isSensitive, createdAt: createdAt)
    }
}
