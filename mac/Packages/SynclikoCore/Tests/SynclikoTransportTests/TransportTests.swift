import Foundation
import Network
import Synchronization
import Testing
import SynclikoProtocol
@testable import SynclikoTransport

/// Thread-safe event log with async waiting.
final class Recorder<E: Sendable>: Sendable {
    private let events = Mutex<[E]>([])

    func record(_ event: E) { events.withLock { $0.append(event) } }

    var all: [E] { events.withLock { $0 } }

    func wait<T>(timeout: TimeInterval = 5, _ match: (E) -> T?) async throws -> T {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let hit = all.lazy.compactMap(match).first { return hit }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw TimeoutError()
    }

    struct TimeoutError: Error {}
}

/// Mac ↔ client over real TLS on localhost.
@Suite(.serialized) struct TransportTests {
    let serverIdentity = try! TLSIdentity.generate(commonName: "Test Mac")
    let clientIdentity = try! TLSIdentity.generate(commonName: "Test Phone")
    let macHello = Hello(deviceId: "mac-1", deviceName: "Test Mac", platform: .macos, appVersion: "test")
    let phoneHello = Hello(deviceId: "android-1", deviceName: "Test Phone", platform: .android, appVersion: "test")

    func startServer(trusted: Set<Data> = []) async throws -> (SyncServer, Recorder<SyncServer.Event>, UInt16) {
        let recorder = Recorder<SyncServer.Event>()
        let server = SyncServer(configuration: .init(identity: serverIdentity, hello: macHello, preferredPort: 0)) { recorder.record($0) }
        server.start(trustedFingerprints: trusted) { port in [Endpoint(host: "127.0.0.1", port: Int(port), kind: .lan)] }
        let port = try await recorder.wait { if case .listening(let p) = $0 { p } else { nil } }
        return (server, recorder, port)
    }

    @Test func identityProducesValidTLSIdentity() throws {
        _ = try serverIdentity.secIdentity()
        #expect(serverIdentity.fingerprint.count == 32)
        #expect(serverIdentity.fingerprint != clientIdentity.fingerprint)
    }

    @Test func pairThenSyncBothWays() async throws {
        let (server, serverEvents, port) = try await startServer()
        defer { server.stop() }
        let token = server.openPairingWindow()

        let clientEvents = Recorder<SyncSession.Event>()
        let client = SyncClient(identity: clientIdentity, hello: phoneHello)
        try client.connect(host: "127.0.0.1", port: port, serverFingerprint: serverIdentity.fingerprint, mode: .pairing(token: token)) {
            clientEvents.record($0)
        }

        // Server asks the user; we accept.
        let candidate = try await serverEvents.wait { if case .pairingRequested(let c) = $0 { c } else { nil } }
        #expect(candidate.fingerprint == clientIdentity.fingerprint)
        #expect(candidate.request.deviceName == "Test Phone")
        #expect(candidate.code == PairingCode.make(macFingerprint: serverIdentity.fingerprint, phoneFingerprint: clientIdentity.fingerprint))
        server.resolvePairing(candidate.id, accept: true)

        let device = try await serverEvents.wait { if case .pairingFinished(let d?, _, _) = $0 { d } else { nil } }
        #expect(device.deviceId == "android-1")
        _ = try await clientEvents.wait { if case .pairResult(let r) = $0, r.accepted { r } else { nil } }
        let macHelloSeen = try await clientEvents.wait { if case .hello(let h) = $0 { h } else { nil } }
        #expect(macHelloSeen.deviceId == "mac-1")
        let peer = try await serverEvents.wait { if case .peerConnected(let p) = $0 { p } else { nil } }
        #expect(peer.hello == phoneHello)
        let endpoints = try await clientEvents.wait { if case .endpoints(let e) = $0 { e } else { nil } }
        #expect(endpoints.first?.port == Int(port))

        // Phone → Mac (text).
        let text = Clip.text("Привет с телефона", origin: "android-1")
        client.send(text)
        let received = try await serverEvents.wait { if case .clipReceived(let c, _) = $0 { c } else { nil } }
        #expect(received == text)
        _ = try await clientEvents.wait { if case .ack(let id) = $0, id == text.id { id } else { nil } }

        // Mac → phone (chunked image, ~700 KB).
        let image = Clip.make(kind: .image, mime: "image/png", content: Data((0..<700_000).map { UInt8($0 % 253) }), origin: "mac-1")
        server.broadcast(image)
        let gotImage = try await clientEvents.wait { if case .clip(let c) = $0, c.kind == .image { c } else { nil } }
        #expect(gotImage == image)
        client.close()
    }

    @Test func pairedDeviceReconnectsWithoutPairing() async throws {
        let (server, serverEvents, port) = try await startServer(trusted: [clientIdentity.fingerprint])
        defer { server.stop() }
        let clientEvents = Recorder<SyncSession.Event>()
        let client = SyncClient(identity: clientIdentity, hello: phoneHello)
        try client.connect(host: "127.0.0.1", port: port, serverFingerprint: serverIdentity.fingerprint) { clientEvents.record($0) }
        _ = try await serverEvents.wait { if case .peerConnected(let p) = $0 { p } else { nil } }
        client.requestLatest()
        _ = try await serverEvents.wait { if case .requestLatest = $0 { true } else { nil } }
        client.close()
        _ = try await serverEvents.wait { if case .peerDisconnected = $0 { true } else { nil } }
    }

    /// It's told why, and then the connection is closed, although the server has forgotten about it by then.
    @Test func removedDeviceIsDisconnected() async throws {
        let (server, serverEvents, port) = try await startServer(trusted: [clientIdentity.fingerprint])
        defer { server.stop() }
        let clientEvents = Recorder<SyncSession.Event>()
        let client = SyncClient(identity: clientIdentity, hello: phoneHello)
        try client.connect(host: "127.0.0.1", port: port, serverFingerprint: serverIdentity.fingerprint) { clientEvents.record($0) }
        _ = try await serverEvents.wait { if case .peerConnected(let p) = $0 { p } else { nil } }
        server.setTrusted([])
        let error = try await clientEvents.wait { if case .remoteError(let e) = $0 { e } else { nil } }
        #expect(error.code == .unauthorized)
        _ = try await clientEvents.wait { if case .closed = $0 { true } else { nil } }
    }

    @Test func unknownDeviceIsRejectedOutsidePairingWindow() async throws {
        let (server, serverEvents, port) = try await startServer()
        defer { server.stop() }
        let clientEvents = Recorder<SyncSession.Event>()
        let client = SyncClient(identity: clientIdentity, hello: phoneHello)
        try client.connect(host: "127.0.0.1", port: port, serverFingerprint: serverIdentity.fingerprint) { clientEvents.record($0) }
        _ = try await clientEvents.wait { if case .closed = $0 { true } else { nil } }
        #expect(!serverEvents.all.contains { if case .peerConnected = $0 { true } else { false } })
    }

    @Test func clientRejectsWrongServerFingerprint() async throws {
        let (server, serverEvents, port) = try await startServer(trusted: [clientIdentity.fingerprint])
        defer { server.stop() }
        let clientEvents = Recorder<SyncSession.Event>()
        let client = SyncClient(identity: clientIdentity, hello: phoneHello)
        try client.connect(host: "127.0.0.1", port: port, serverFingerprint: Data(count: 32)) { clientEvents.record($0) }
        _ = try await clientEvents.wait { if case .closed = $0 { true } else { nil } }
        #expect(!clientEvents.all.contains { if case .secured = $0 { true } else { false } })
        #expect(!serverEvents.all.contains { if case .peerConnected = $0 { true } else { false } })
    }

    @Test func badPairingTokenIsRejected() async throws {
        let (server, serverEvents, port) = try await startServer()
        defer { server.stop() }
        _ = server.openPairingWindow()
        let clientEvents = Recorder<SyncSession.Event>()
        let client = SyncClient(identity: clientIdentity, hello: phoneHello)
        try client.connect(host: "127.0.0.1", port: port, serverFingerprint: serverIdentity.fingerprint, mode: .pairing(token: Data(count: 16))) {
            clientEvents.record($0)
        }
        let error = try await clientEvents.wait { if case .remoteError(let e) = $0 { e } else { nil } }
        #expect(error.code == .badToken)
        #expect(!serverEvents.all.contains { if case .pairingRequested = $0 { true } else { false } })
    }

    /// Unpaired on the phone only, or its settings were reset: the Mac still trusts the certificate.
    @Test func trustedPhoneCanPairAgain() async throws {
        let (server, serverEvents, port) = try await startServer(trusted: [clientIdentity.fingerprint])
        defer { server.stop() }
        let token = server.openPairingWindow()
        let clientEvents = Recorder<SyncSession.Event>()
        let client = SyncClient(identity: clientIdentity, hello: phoneHello)
        try client.connect(host: "127.0.0.1", port: port, serverFingerprint: serverIdentity.fingerprint, mode: .pairing(token: token)) { clientEvents.record($0) }
        let candidate = try await serverEvents.wait { if case .pairingRequested(let c) = $0 { c } else { nil } }
        server.resolvePairing(candidate.id, accept: true)
        _ = try await clientEvents.wait { if case .pairResult(let r) = $0, r.accepted { r } else { nil } }
        _ = try await serverEvents.wait { if case .peerConnected(let p) = $0 { p } else { nil } }
        client.close()
    }

    @Test func confirmingAfterThePhoneLeftIsReported() async throws {
        let (server, serverEvents, port) = try await startServer()
        defer { server.stop() }
        let token = server.openPairingWindow()
        let client = SyncClient(identity: clientIdentity, hello: phoneHello)
        try client.connect(host: "127.0.0.1", port: port, serverFingerprint: serverIdentity.fingerprint, mode: .pairing(token: token)) { _ in }
        let candidate = try await serverEvents.wait { if case .pairingRequested(let c) = $0 { c } else { nil } }
        client.close()
        _ = try await serverEvents.wait { if case .pairingFinished(nil, let id, _) = $0, id == candidate.id { true } else { nil } }
        let before = serverEvents.all.count
        server.resolvePairing(candidate.id, accept: true)
        _ = try await serverEvents.wait { _ in serverEvents.all.count > before ? true : nil }
        guard case .pairingFinished(nil, candidate.id, _) = serverEvents.all.last else { Issue.record("no answer"); return }
    }

    /// Connections that never start TLS must not keep the paired phone out.
    @Test func idleConnectionsDoNotBlockThePhone() async throws {
        let (server, serverEvents, port) = try await startServer(trusted: [clientIdentity.fingerprint])
        defer { server.stop() }
        let idle = (0..<6).map { _ in NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp) }
        for connection in idle { connection.start(queue: .global()) }
        defer { for connection in idle { connection.cancel() } }
        try await Task.sleep(for: .milliseconds(300))
        let client = SyncClient(identity: clientIdentity, hello: phoneHello)
        try client.connect(host: "127.0.0.1", port: port, serverFingerprint: serverIdentity.fingerprint) { _ in }
        _ = try await serverEvents.wait { if case .peerConnected(let p) = $0 { p } else { nil } }
        client.close()
    }

    @Test func bigClipThenSmallOneAndDeliveryIsReported() async throws {
        let (server, serverEvents, port) = try await startServer(trusted: [clientIdentity.fingerprint])
        defer { server.stop() }
        let clientEvents = Recorder<SyncSession.Event>()
        let client = SyncClient(identity: clientIdentity, hello: phoneHello)
        try client.connect(host: "127.0.0.1", port: port, serverFingerprint: serverIdentity.fingerprint) { clientEvents.record($0) }
        _ = try await clientEvents.wait { if case .hello(let h) = $0 { h } else { nil } }
        _ = try await serverEvents.wait { if case .peerConnected(let p) = $0 { p } else { nil } }
        let big = Clip.make(kind: .image, mime: "image/png", content: Data(count: SynclikoProtocol.maxClipSize), origin: "mac-1")
        server.broadcast(big)
        _ = try await clientEvents.wait(timeout: 20) { if case .clip(let c) = $0, c.id == big.id { true } else { nil } }
        _ = try await serverEvents.wait { if case .clipDelivered(big.id, _) = $0 { true } else { nil } }
        // The small one is the last to arrive, whether or not the second big one made it.
        server.broadcast(Clip.make(kind: .image, mime: "image/png", content: Data(count: SynclikoProtocol.maxClipSize), origin: "mac-1"))
        let small = Clip.text("newest", origin: "mac-1")
        server.broadcast(small)
        _ = try await clientEvents.wait { if case .clip(let c) = $0, c.id == small.id { true } else { nil } }
        try await Task.sleep(for: .milliseconds(300))
        let last = clientEvents.all.compactMap { if case .clip(let c) = $0 { c.id } else { nil } }.last
        #expect(last == small.id)
        client.close()
    }

    @Test func pausedDevicesSayHelloAgain() async throws {
        let (server, serverEvents, port) = try await startServer(trusted: [clientIdentity.fingerprint])
        defer { server.stop() }
        let clientEvents = Recorder<SyncSession.Event>()
        let client = SyncClient(identity: clientIdentity, hello: phoneHello)
        try client.connect(host: "127.0.0.1", port: port, serverFingerprint: serverIdentity.fingerprint) { clientEvents.record($0) }
        _ = try await serverEvents.wait { if case .peerConnected(let p) = $0 { p } else { nil } }
        server.setPaused(true)
        _ = try await clientEvents.wait { if case .hello(let h) = $0, h.paused == true { true } else { nil } }
        // A paused phone gets no broadcasts until it resumes.
        var paused = phoneHello
        paused.paused = true
        client.session?.send(.hello(paused))
        _ = try await serverEvents.wait { if case .peerUpdated(let p) = $0, p.hello.paused == true { true } else { nil } }
        let skipped = Clip.text("while paused", origin: "mac-1"), sent = Clip.text("after", origin: "mac-1")
        server.broadcast(skipped)
        server.send(skipped, to: clientIdentity.fingerprint)
        paused.paused = false
        client.session?.send(.hello(paused))
        _ = try await serverEvents.wait { if case .peerUpdated(let p) = $0, p.hello.paused == false { true } else { nil } }
        server.broadcast(sent)
        _ = try await clientEvents.wait { if case .clip(let c) = $0, c.id == sent.id { true } else { nil } }
        #expect(!clientEvents.all.contains { if case .clip(let c) = $0 { c.id == skipped.id } else { false } })
        client.close()
    }

    /// Resumed while a phone is connecting, after it got the first hello and before it answered.
    @Test func resumingDuringTheHelloExchangeIsAnnounced() async throws {
        let (server, _, port) = try await startServer(trusted: [clientIdentity.fingerprint])
        defer { server.stop() }
        server.setPaused(true)
        let queue = DispatchQueue(label: "test.client")
        let pin = serverIdentity.fingerprint
        let tls = try TLS.options(identity: clientIdentity, queue: queue) { $0 == pin }
        let session = SyncSession(connection: NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: TLS.parameters(tls)), queue: queue)
        let events = Recorder<SyncSession.Event>()
        queue.sync { session.start { _, event in events.record(event) } }
        _ = try await events.wait { if case .hello(let h) = $0, h.paused == true { true } else { nil } }
        server.setPaused(false) // the phone hasn't said hello yet
        _ = try await events.wait { if case .hello(let h) = $0, h.paused == false { true } else { nil } }
        session.close()
    }

    // MARK: - Going over to version 2

    /// A phone that says its key hears where the Mac's network is, in the same connection and in every later hello.
    @Test func tellsOnePhoneAboutTheNetwork() async throws {
        let other = try TLSIdentity.generate(commonName: "Old Phone")
        let (server, serverEvents, port) = try await startServer(trusted: [clientIdentity.fingerprint, other.fingerprint])
        defer { server.stop() }
        let (new, old) = (Recorder<SyncSession.Event>(), Recorder<SyncSession.Event>())
        var hello = phoneHello
        hello.netKey = Data("phone key".utf8).base64URLEncoded
        let phone = SyncClient(identity: clientIdentity, hello: hello), oldPhone = SyncClient(identity: other, hello: phoneHello)
        try phone.connect(host: "127.0.0.1", port: port, serverFingerprint: serverIdentity.fingerprint) { new.record($0) }
        try oldPhone.connect(host: "127.0.0.1", port: port, serverFingerprint: serverIdentity.fingerprint) { old.record($0) }
        let peer = try await serverEvents.wait { if case .peerConnected(let p) = $0, p.hello.netKey != nil { p } else { nil } }
        #expect(peer.hello.netKey == hello.netKey && peer.fingerprint == clientIdentity.fingerprint)
        _ = try await serverEvents.wait { if case .peerConnected(let p) = $0, p.hello.netKey == nil { p } else { nil } }

        server.setNetwork(.init(key: Data("mac key".utf8), port: 47833, net: "NET"), for: clientIdentity.fingerprint)
        let told = try await new.wait { if case .hello(let h) = $0, h.net != nil { h } else { nil } }
        #expect(told.net == "NET" && told.netPort == 47833 && told.netKey == Data("mac key".utf8).base64URLEncoded)
        server.setPaused(true)
        let paused = try await new.wait { if case .hello(let h) = $0, h.paused == true { h } else { nil } }
        #expect(paused.net == "NET")
        let oldPaused = try await old.wait { if case .hello(let h) = $0, h.paused == true { h } else { nil } }
        #expect(oldPaused.net == nil && oldPaused.netKey == nil, "that is nobody else's business")

        // It has come over: its connection ends without the message that makes a phone ask to pair again.
        server.release(clientIdentity.fingerprint)
        _ = try await new.wait { if case .closed = $0 { true } else { nil } }
        #expect(!new.all.contains { if case .remoteError = $0 { true } else { false } })
        let later = Recorder<SyncSession.Event>()
        try phone.connect(host: "127.0.0.1", port: port, serverFingerprint: serverIdentity.fingerprint) { later.record($0) }
        _ = try await later.wait { if case .closed = $0 { true } else { nil } }
        #expect(!later.all.contains { if case .hello = $0 { true } else { false } }, "and it can't come back that way")
        #expect(!old.all.contains { if case .closed = $0 { true } else { false } })
    }

    /// Versions before 0.6 read a hello with fields they don't know, and the other way round.
    @Test func newFieldsAreOptional() throws {
        struct OldHello: Codable { var protocolVersion: Int, deviceId: String, deviceName: String, platform: Platform, appVersion: String, paused: Bool? }
        var hello = macHello
        (hello.netKey, hello.netPort, hello.net) = ("KEY", 47833, "NET")
        let old = try JSONDecoder().decode(OldHello.self, from: JSONEncoder().encode(hello))
        #expect(old.deviceId == hello.deviceId)
        #expect(try JSONDecoder().decode(Hello.self, from: JSONEncoder().encode(old)).netKey == nil)
        #expect(!String(decoding: try JSONEncoder().encode(phoneHello), as: UTF8.self).contains("net"))
        let device = Data(#"{"fingerprintHex":"aa","deviceId":"a","name":"n","platform":"android","pairedAt":0}"#.utf8)
        #expect(try JSONDecoder().decode(PairedDevice.self, from: device).netKey == nil)
    }

    @Test func recognisesTailscaleAddresses() {
        for address in ["100.101.1.2:5555", "fd7a:115c:a1e0::1.5555", "[fd7a:115c:a1e0::1]:5555", "::ffff:100.64.0.1.443"] {
            #expect(ConnectedPeer.isTailscale(address), "\(address)")
        }
        for address in ["192.168.1.2:5555", "100.1.2.3:5555", "fe80::1%en0.5555", "10.100.64.1:80"] {
            #expect(!ConnectedPeer.isTailscale(address), "\(address)")
        }
    }

    /// Quitting while a phone is connected must not cost the Mac its port: phones that reach it over Tailscale
    /// (no Bonjour) only know the last one.
    @Test func restartKeepsThePort() async throws {
        let (first, firstEvents, port) = try await startServer(trusted: [clientIdentity.fingerprint])
        let client = SyncClient(identity: clientIdentity, hello: phoneHello)
        try client.connect(host: "127.0.0.1", port: port, serverFingerprint: serverIdentity.fingerprint) { _ in }
        _ = try await firstEvents.wait { if case .peerConnected(let p) = $0 { p } else { nil } }
        first.stop()

        let events = Recorder<SyncServer.Event>()
        let second = SyncServer(configuration: .init(identity: serverIdentity, hello: macHello, preferredPort: port)) { events.record($0) }
        defer { second.stop() }
        second.start(trustedFingerprints: [])
        let newPort = try await events.wait(timeout: 45) { if case .listening(let p) = $0 { p } else { nil } }
        #expect(newPort == port)
    }

    /// Another program on the port: move at once, to the port used last time if there is one.
    @Test func movesToTheFallbackPortWhenTaken() async throws {
        let (first, _, taken) = try await startServer()
        defer { first.stop() }
        let (other, _, fallback) = try await startServer()
        other.stop()
        try await Task.sleep(for: .milliseconds(200))
        let events = Recorder<SyncServer.Event>()
        let second = SyncServer(configuration: .init(identity: serverIdentity, hello: macHello, preferredPort: taken, fallbackPort: fallback)) { events.record($0) }
        defer { second.stop() }
        second.start(trustedFingerprints: [])
        let port = try await events.wait(timeout: 3) { if case .listening(let p) = $0 { p } else { nil } }
        #expect(port == fallback)
    }

    @Test func listsInterfaces() {
        for endpoint in NetworkInterfaces.endpoints(port: 1) { #expect(!endpoint.host.isEmpty) }
    }
}
