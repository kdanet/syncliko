import Foundation
import Synchronization
import SynclikoNetwork
import SynclikoProtocol
import Testing
@testable import SynclikoTransport

/// Phones that were paired over version 1 come over to the network, as the Mac app and the new phone app do it: the server of version 1 and the node
/// side by side, with nothing but what both make public.
@Suite(.serialized) struct ComingOverTests {
    /// The Mac: both protocols, and the pins of version 1.
    private final class Mac: Sendable {
        let identity: TLSIdentity
        let server: SyncServer
        let node: NetworkNode
        let events: Recorder<SyncServer.Event>
        let folder = FileManager.default.temporaryDirectory.appending(path: "syncliko-\(UUID().uuidString)")
        let port: UInt16

        init(trusting phones: [Phone]) async throws {
            identity = try .generate(commonName: "Test Mac")
            node = try await .start(.local("Mac", folder))
            let events = Recorder<SyncServer.Event>()
            self.events = events
            var configuration = SyncServer.Configuration(identity: identity, hello: Hello(deviceId: "mac", deviceName: "Mac", platform: .macos, appVersion: "0.6"), preferredPort: 0)
            configuration.bind = "127.0.0.1"
            server = SyncServer(configuration: configuration) { events.record($0) }
            server.start(trustedFingerprints: Set(phones.map(\.identity.fingerprint)))
            port = try await events.wait { if case .listening(let port) = $0 { port } else { nil } }
        }

        /// The first hello of a phone over version 1.
        func hello(of phone: Phone) async throws -> Hello {
            try await events.wait { if case .peerConnected(let peer) = $0, peer.fingerprint == phone.identity.fingerprint { peer.hello } else { nil } }
        }

        /// Lets it in and tells it so.
        func letIn(_ phone: Phone) async throws {
            let key = try #require(await hello(of: phone).netKey.flatMap { Data(base64URLEncoded: $0) })
            let net = try await node.admit(key, name: phone.name, os: "android")
            server.setNetwork(.init(key: node.publicKey, port: await node.port, net: net.description), for: phone.identity.fingerprint)
        }

        func stop() async {
            server.stop()
            await node.stop()
            try? FileManager.default.removeItem(at: folder)
        }
    }

    private final class Phone: Sendable {
        let name: String
        let identity: TLSIdentity
        let client: SyncClient
        let node: NetworkNode?
        let events = Recorder<SyncSession.Event>()
        let news = Recorder<NetworkNode.Event>()
        let folder = FileManager.default.temporaryDirectory.appending(path: "syncliko-\(UUID().uuidString)")

        init(_ name: String, isNew: Bool) async throws {
            self.name = name
            identity = try .generate(commonName: name)
            node = isNew ? try await .start(.local(name, folder)) : nil
            var hello = Hello(deviceId: name, deviceName: name, platform: .android, appVersion: isNew ? "0.6" : "0.5")
            hello.netKey = node?.publicKey.base64URLEncoded
            client = SyncClient(identity: identity, hello: hello)
            if let events = node?.events() { Task { [news] in for await event in events { news.record(event) } } }
        }

        func connect(_ mac: Mac) throws {
            try client.connect(host: "127.0.0.1", port: mac.port, serverFingerprint: mac.identity.fingerprint) { [events] in events.record($0) }
        }

        /// What the Mac says about the network, and the way there.
        func goOver() async throws {
            let hello = try await events.wait { if case .hello(let hello) = $0, hello.net != nil { hello } else { nil } }
            let net = try #require(hello.net.flatMap { Hash($0) }), key = try #require(hello.netKey.flatMap { Data(base64URLEncoded: $0) }), port = try #require(hello.netPort)
            await node?.expect(net, from: key, name: hello.deviceName, hosts: ["127.0.0.1"], port: UInt16(port))
        }

        func stop() async {
            client.close()
            await node?.stop()
            try? FileManager.default.removeItem(at: folder)
        }
    }

    private func until(_ what: Comment, _ check: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while ContinuousClock.now < deadline {
            if await check() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        Issue.record(what)
    }

    @Test func oneComesOverAndTheOldOneStays() async throws {
        let (old, new) = try await (Phone("Old", isNew: false), Phone("Pixel", isNew: true))
        let mac = try await Mac(trusting: [old, new])
        try old.connect(mac)
        try new.connect(mac)
        #expect(try await mac.hello(of: old).netKey == nil)
        try await mac.letIn(new)
        // Until it's there, version 1 goes on.
        mac.server.send(.text("still the old way", origin: "mac"), to: new.identity.fingerprint)
        _ = try await new.events.wait { if case .clip(let clip) = $0, clip.text == "still the old way" { true } else { nil } }
        try await new.goOver()
        try await until("the phone came over") { await mac.node.status().devices.first.map { $0.name == "Pixel" && $0.link != .away } == true }
        mac.server.release(new.identity.fingerprint)
        _ = try await new.events.wait { if case .closed = $0 { true } else { nil } }
        #expect(!new.events.all.contains { if case .remoteError = $0 { true } else { false } }, "it isn't told that it was removed")

        // A copy from the old phone goes on into the network, and one from there to the old phone. Each once.
        old.client.send(.text("from the old one", origin: "Old"))
        let clip = try await mac.events.wait { if case .clipReceived(let clip, _) = $0 { clip } else { nil } }
        #expect(await mac.node.copy(.text(clip.text ?? ""), as: await mac.node.copied(ago: .seconds(1))) == 1)
        _ = try await new.news.wait(timeout: 10) { if case .clip(let clip, _, apply: true) = $0, clip.text == "from the old one" { true } else { nil } }
        #expect(!new.events.all.contains { if case .clip(let clip) = $0 { clip.text == "from the old one" } else { false } }, "not over version 1, too")
        #expect(!old.events.all.contains { if case .hello(let hello) = $0 { hello.net != nil } else { false } }, "the old phone hears nothing of the network")
        for phone in [old, new] { await phone.stop() }
        await mac.stop()
    }

    /// The user removes the phone after it was let in and before it came over.
    @Test func removedHalfwayItIsOutOfBoth() async throws {
        let phone = try await Phone("Pixel", isNew: true)
        let mac = try await Mac(trusting: [phone])
        try phone.connect(mac)
        try await mac.letIn(phone)
        _ = try await phone.events.wait { if case .hello(let hello) = $0, hello.net != nil { true } else { nil } }
        let publicKey = try #require(phone.node?.publicKey)
        try await mac.node.remove([DeviceKey(spki: publicKey)])
        mac.server.setTrusted([])
        _ = try await phone.events.wait { if case .remoteError(let error) = $0, error.code == .unauthorized { true } else { nil } }
        try await phone.goOver()
        _ = try await phone.news.wait(timeout: 20) { if case .pairingFailed = $0 { true } else { nil } }
        #expect(await mac.node.status().devices.isEmpty)
        await #expect(throws: NetworkNode.Failure.wasRemoved) { try await mac.node.admit(publicKey, name: "Pixel", os: "android") }
        await phone.stop()
        await mac.stop()
    }
}

private extension NetworkNode.Configuration {
    /// On 127.0.0.1 only, on any port, without Bonjour.
    static func local(_ name: String, _ folder: URL) throws -> Self {
        var configuration = Self(identity: try .generate(), store: NetworkFileStore(folder.appending(path: "state.json")), name: name, version: "0.6", received: folder)
        (configuration.port, configuration.bind, configuration.discovers) = (0, "127.0.0.1", false)
        return configuration
    }
}
