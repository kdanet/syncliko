import Foundation
import Network
import Testing
@testable import SynclikoNetwork

/// Several devices on one machine, over real TCP and TLS: the scenarios of linux/crates/net/tests/network.rs, and some more.
@Suite(.serialized) struct NetworkTests {
    @Test func pairedOnceKnownToAll() async throws {
        let (mac, phone, pc) = try await (TestDevice("Mac"), TestDevice("Pixel"), TestDevice("PC"))
        try await pair(mac, phone)
        try await mac.sees(1)
        try await phone.sees(1)
        try await pair(pc, phone) // the PC shows the code, the phone brings it into its network
        for device in [mac, phone, pc] { try await device.sees(2) }
        #expect(await mac.node.status().devices.first { $0.name == "PC" }?.addedBy == "Pixel")

        #expect(await pc.copy("от ПК всем") == 2)
        try await mac.gets("от ПК всем")
        try await phone.gets("от ПК всем")
        await phone.copy("https://a.example")
        try await mac.gets("https://a.example")
        try await pc.gets("https://a.example")

        // A big one: announced, and fetched once by each.
        let picture = image(5_000_000)
        await mac.node.copy(.image(picture, mime: "image/png", isSensitive: true))
        for device in [phone, pc] {
            let clip = try await device.getsImage()
            #expect(clip.content == picture && clip.isSensitive && clip.origin == mac.key)
        }

        // The phone is lost and removed on the PC. The Mac hears of it and stays.
        try await pc.node.remove([phone.key])
        try await phone.log.wait("the news") { if case .removed(by: "PC") = $0 { () } else { nil } }
        try await mac.sees(1)
        try await pc.sees(1)
        await mac.copy("после удаления")
        try await pc.gets("после удаления")
        #expect(await phone.node.current()?.kind == "image", "the phone still has the image and nothing newer")
        #expect(await phone.copy("я ещё тут") == 0)
        for device in [mac, phone, pc] { await device.stop() }
    }

    @Test func survivesARestartAndBringsWhatWasMissed() async throws {
        let (a, b) = try await (TestDevice("A"), TestDevice("B"))
        try await pair(a, b)
        try await a.sees(1)
        try await b.sees(1)
        let port = await b.node.port
        await b.node.sleep()
        await b.node.stop()
        try await a.sees(0)
        await a.copy("пока тебя не было")
        let again = try await TestDevice(restarted: b)
        #expect(again.key == b.key)
        #expect(await again.node.port == port, "the same port")
        try await again.gets("пока тебя не было")
        await again.copy("и обратно")
        try await a.gets("и обратно")
        await a.stop()
        await again.stop()
    }

    @Test func aServerGetsNothingByItself() async throws {
        let (mac, vps) = try await (TestDevice("Mac"), TestDevice("vps-1", headless: true))
        try await pair(mac, vps)
        try await mac.sees(1)
        try await vps.sees(1)
        #expect(await vps.node.status().isLimited)
        #expect(await mac.copy("секрет") == 0)
        #expect(await vps.node.ask())
        let key = try await mac.log.wait("the question") { if case .asked(let key, name: "vps-1") = $0 { key } else { nil } }
        #expect(await vps.node.current() == nil)
        await mac.node.give(key, true)
        try await vps.gets("секрет")
        await vps.copy("вывод команды")
        try await mac.log.wait("an offer") { if case .offered(let clip, from: "vps-1") = $0, clip.text == "вывод команды" { () } else { nil } }
        #expect(await mac.node.current()?.text == "секрет")
        await #expect(throws: NetworkNode.Failure.notAllowed) { try await vps.node.remove([mac.key]) }
        // Its files need an OK.
        let file = vps.folder.appending(path: "log.txt")
        try Data("ok".utf8).write(to: file)
        let id = try await vps.node.sendFile(file, to: mac.key)
        try await mac.log.wait("a question") { if case .file(let t) = $0, t.id == id, t.state == .asking { () } else { nil } }
        await mac.node.allowFile(id)
        #expect(try await mac.file()?.lastPathComponent == "log.txt")
        // An OK given while the server is away counts when it's back.
        let late = try await vps.node.sendFile(file, to: mac.key)
        try await mac.log.wait("a question") { if case .file(let t) = $0, t.id == late, t.state == .asking { () } else { nil } }
        await vps.node.setDevice(mac.key, on: false)
        try await mac.sees(0)
        await mac.node.allowFile(late)
        await vps.node.setDevice(mac.key, on: true)
        #expect(try await mac.file()?.lastPathComponent == "log 2.txt")
        await mac.stop()
        await vps.stop()
    }

    @Test func filesArriveWholeAndGoOnAfterABreak() async throws {
        let (a, b) = try await (TestDevice("A"), TestDevice("B"))
        try await pair(a, b)
        try await a.sees(1)
        try await b.sees(1)
        let file = a.folder.appending(path: "отчёт.bin")
        let content = Data((0..<30_000_000).map { UInt8(truncatingIfNeeded: $0 ^ $0 >> 9) })
        try content.write(to: file)
        _ = try await a.node.sendFile(file, to: b.key)
        try await b.log.wait("a part") { if case .file(let t) = $0, t.bytes > 3_000_000 { () } else { nil } }
        await a.node.setDevice(b.key, on: false) // hangs up in the middle
        try await a.sees(0)
        await a.node.setDevice(b.key, on: true)
        let place = try #require(try await b.file())
        #expect(place.lastPathComponent == "отчёт.bin")
        #expect(try Data(contentsOf: place) == content)
        #expect(try await a.file() == nil)
        _ = try await a.node.sendFile(file, to: b.key)
        #expect(try await b.file()?.lastPathComponent == "отчёт 2.bin")
        // One that isn't there fails, and doesn't stop the next.
        _ = try await a.node.sendFile(a.folder.appending(path: "nothing"), to: b.key)
        await #expect(throws: NetworkTransfer.Failure.failed) { try await b.file() }
        _ = try await a.node.sendFile(file, to: b.key)
        #expect(try await b.file()?.lastPathComponent == "отчёт 3.bin")
        await a.stop()
        await b.stop()
    }

    @Test func refusesStrangersAndUsedCodes() async throws {
        let (a, b, c) = try await (TestDevice("A"), TestDevice("B"), TestDevice("C"))
        let url = try await a.node.openPairing().url
        await b.node.join(.invite(url))
        _ = try await a.digits()
        await a.node.answer(false)
        #expect(try await b.failure() == .declined)
        await c.node.join(.invite(url))
        #expect(try await c.failure() == .expired)
        await c.node.join(.invite("syncliko://pair/AAAA"))
        #expect(try await c.failure() == .badInvite)
        #expect(await a.node.status().devices.isEmpty)
        #expect(await a.node.status().networks.isEmpty)
        for device in [a, b, c] { await device.stop() }
    }

    /// Without an invite: both users picked the other device and compare digits.
    @Test func comparingDigits() async throws {
        let (a, b) = try await (TestDevice("A"), TestDevice("B"))
        try await a.node.openPairing(compare: true)
        await b.node.joinForTest(a.key, at: await a.node.port)
        // The joining one first: only it hears why, should it fail.
        let (two, one) = try await (b.digits(), a.digits())
        #expect(one == two && one.count == 7)
        await b.node.answer(true)
        await a.node.answer(true)
        try await a.paired()
        try await b.paired()
        try await a.sees(1)
        try await b.sees(1)
        await a.stop()
        await b.stop()
    }

    @Test func aFailedPairingLeavesNoNetworkBehind() async throws {
        let (a, b) = try await (TestDevice("A"), TestDevice("B"))
        await b.node.join(.invite(try await a.node.openPairing().url))
        _ = try await (a.digits(), b.digits())
        await a.node.answer(true) // starts a network
        #expect(await a.node.status().networks.count == 1)
        await b.node.answer(false)
        #expect(try await a.failure() == .declined)
        #expect(await a.node.status().networks.isEmpty)
        await a.stop()
        await b.stop()
    }

    @Test func aPausedOrSwitchedOffDeviceGetsNothing() async throws {
        let (a, b) = try await (TestDevice("A"), TestDevice("B"))
        try await pair(a, b)
        try await a.sees(1)
        try await b.sees(1)
        await b.node.setMode(.paused)
        try await a.until("paused") { $0.devices.first?.link == .paused }
        #expect(await a.copy("в паузе") == 0)
        await b.node.setMode(.auto)
        try await b.gets("в паузе") // still fresh
        await b.node.setMode(.ask)
        try await a.until("not paused") { $0.devices.first?.link == .connected(overlay: false) }
        // The mode is told with a hello, which may still be on its way.
        try await Task.sleep(for: .milliseconds(300))
        #expect(await a.copy("по просьбе") == 0)
        #expect(await b.node.ask())
        try await b.gets("по просьбе")
        await a.stop()
        await b.stop()
    }

    @Test func leavingAndSleeping() async throws {
        let (a, b) = try await (TestDevice("A"), TestDevice("B"))
        try await pair(a, b)
        try await a.sees(1)
        try await b.sees(1)
        // Nobody calls a sleeping device, and it calls nobody.
        await b.node.sleep()
        try await a.sees(0)
        try await Task.sleep(for: .seconds(4))
        #expect(await a.node.status().devices.first?.link == .away)
        await b.node.wake()
        try await a.sees(1)
        try await b.sees(1)
        try await b.node.leave()
        try await a.until("alone") { $0.devices.isEmpty }
        #expect(await b.node.status().networks.isEmpty)
        // And back again, by a new pairing.
        try await pair(a, b)
        try await a.sees(1)
        await a.stop()
        await b.stop()
    }

    @Test func thePortIsKeptOrAnotherTaken() async throws {
        let a = try await TestDevice("A")
        var c = a.configuration
        c.identity = try .generate()
        c.store = NetworkFileStore(a.folder.appending(path: "other.json"))
        c.port = await a.node.port
        let other = try await NetworkNode.start(c)
        #expect(await other.port != 0)
        #expect(await other.port != a.node.port)
        await other.stop()
        await a.stop()
    }

    /// What a stranger sends before it's a member leads nowhere, and four idle ones don't keep a member out.
    @Test func strangersAreShutOut() async throws {
        let (a, b) = try await (TestDevice("A"), TestDevice("B"))
        try await pair(a, b)
        try await a.sees(1)
        await b.node.stop()
        try await a.sees(0)
        var strangers: [Call] = []
        for i in 0..<6 {
            // The fifth and sixth may be hung up on at once.
            guard let call = try await Call(a, as: .generate()) else { continue }
            strangers.append(call)
            if i == 0 {
                call.wire.post(.requestLatest(RequestLatest()))
                try await call.events.wait("the end") { if case .closed = $0 { () } else { nil } }
            }
            if i == 1 {
                call.wire.post(.netState(NetState(nets: await a.node.status().networks.map { NetSummary(count: 1, digest: "", net: $0.description) })))
                // It shows its statements to anybody who knows the network, and closes in the end.
                call.wire.post(.netDone)
                call.wire.post(.netDone)
                try await call.events.wait("a refusal") { if case .message(.error(let e), _) = $0, e.code == "unauthorized" { () } else { nil } }
            }
        }
        #expect(await a.node.status().devices.count == 1)
        let again = try await TestDevice(restarted: b)
        try await again.sees(1)
        for call in strangers { call.end() }
        await a.stop()
        await again.stop()
    }

    /// What is learnt while two devices compare their statements reaches the other one all the same.
    @Test func newsDuringAnExchangeIsNotLost() async throws {
        let (a, b, c) = try await (TestDevice("A"), TestDevice("B"), TestDevice("C"))
        try await pair(a, b)
        try await pair(a, c)
        try await a.sees(2)
        for device in [b, c] { await device.node.stop() }
        try await a.sees(0)
        let call = try #require(try await Call(a, as: b.configuration.identity))
        let net = try #require(await a.node.status().networks.first)
        call.wire.post(.netState(NetState(nets: [NetSummary(count: 0, digest: "", net: net.description)])))
        try await call.events.wait("its statements") { if case .message(.netDone, _) = $0 { () } else { nil } }
        try await a.node.remove([c.key])
        call.wire.post(.netDone)
        call.wire.post(.netDone)
        try await call.events.wait("the removal") {
            if case .message(.netStatement(_, let bytes), _) = $0, Statement(bytes: bytes, signature: Data())?.removes(c.key) == true { () } else { nil }
        }
        call.end()
        for device in [a, b, c] { await device.stop() }
    }

    @Test func passesClipsOn() async throws {
        let (a, b, c) = try await (TestDevice("A"), TestDevice("B"), TestDevice("C"))
        try await pair(c, a)
        try await pair(c, b)
        for device in [a, b, c] { try await device.sees(2) }
        await a.node.cutForTest(b.key)
        await b.node.cutForTest(a.key)
        try await a.sees(1)
        #expect(await a.copy("через C") == 1)
        try await b.gets("через C")
        let picture = image(1_000_000)
        #expect(await b.node.copy(.image(picture, mime: "image/png")) == 1)
        #expect(try await a.getsImage().content == picture)
        // Not to a device that is switched off where it was copied.
        await a.node.setDevice(b.key, on: false)
        #expect(await a.copy("не для B") == 1)
        try await c.gets("не для B")
        await a.copy("совсем")
        try await c.gets("совсем")
        #expect(await b.node.current()?.kind == "image")
        for device in [a, b, c] { await device.stop() }
    }

    /// Both said goodbye, so neither expects the other to be awake.
    @Test func bothWakeUpAgain() async throws {
        let (a, b) = try await (TestDevice("A"), TestDevice("B"))
        try await pair(a, b)
        try await a.sees(1)
        await a.node.sleep()
        await b.node.sleep()
        await a.node.wake()
        try await Task.sleep(for: .seconds(1))
        await b.node.wake()
        try await a.sees(1)
        try await b.sees(1)
        await a.stop()
        await b.stop()
    }

    /// Bytes that make no sense, and numbers at the limits, must not bring the app down.
    @Test func survivesNonsenseFromAMember() async throws {
        let (a, b) = try await (TestDevice("A"), TestDevice("B"))
        try await pair(a, b)
        try await a.sees(1)
        try await b.sees(1)
        let net = try #require(await a.node.status().networks.first)
        await b.node.sayForTest(to: a.key, [
            .ping(Ping(t: .max)), .want(At(id: "x", offset: .max)), .clipChunk(At(id: "x", offset: .max), Data([1])), .fileAccept(At(id: "x", offset: .max)),
            .fileOffer(FileOffer(id: "", size: .max)), .fileOffer(FileOffer(id: "../..", name: "../x", size: .max)), .fileChunk(At(id: "../..", offset: 0), Data([1])),
            .fileEnd(FileEnd(id: "../..", size: .max)), .peers(Peers(peers: [Peer(endpoints: [Endpoint(host: "\u{0}", kind: "", port: 1)], key: "x", seen: .max)])),
            .netStatement(NetStatement(sig: "!"), Data([0xFF])), .netDone, .netInvite(NetInvite(net: "x")), .ack(Ack(device: "x", id: "")),
            .hello(Hello(mode: "later", now: .max, seq: .max)),
            .clip(ClipHeader(age: .max, createdAt: .min, id: "old", kind: "text", mime: "", net: net.description, origin: b.key.description, sensitive: false, sha256: hex(Hash.of(Data([65])).data), size: 1, stamp: 5), Data([65])),
            .hello(Hello(mode: "auto", protocolVersion: 2)),
        ])
        try await a.log.wait("an old clip") { if case .clip(let clip, _, apply: false) = $0, clip.id == "old", clip.createdAt < Date() { () } else { nil } }
        await a.copy("цел")
        try await b.gets("цел")
        // A stamp out of range ends the connection, and a new one follows.
        await b.node.sayForTest(to: a.key, [.hello(Hello(highest: .max))])
        try await a.sees(0)
        try await a.sees(1)
        await a.stop()
        await b.stop()
    }
}

/// A connection to a device that says what the test wants.
final class Call: Sendable {
    let wire: Wire
    let events = EventLog<Wire.Event>()

    /// nil if the device hangs up at once.
    init?(_ device: TestDevice, as identity: NetworkIdentity) async throws {
        let queue = DispatchQueue(label: "call")
        let parameters = try Secure.parameters(identity, expected: device.key, queue: queue)
        let port = try #require(NWEndpoint.Port(rawValue: await device.node.port))
        let (ends, end) = AsyncStream.makeStream(of: Secured?.self)
        let handshake = Handshake(NWConnection(host: "127.0.0.1", port: port, using: parameters), queue: queue) { end.yield($0) }
        let secured = await ends.first { _ in true }
        withExtendedLifetime(handshake) {}
        guard let secured, let secured else { return nil }
        let (arriving, arrive) = AsyncStream.makeStream(of: Wire.Event.self)
        wire = Wire(id: 0, secured, queue: queue) { arrive.yield($0) }
        Task { [events] in for await event in arriving { await events.add(event) } }
    }

    func end() { wire.queue.async { [wire] in wire.close() } }
}

extension NetworkNode {
    /// As if Bonjour had found the device.
    func joinForTest(_ key: DeviceKey, at port: UInt16) { joining = dial(.pair(.compare, nil, key), key, [.address(Endpoint(host: "127.0.0.1", kind: "lan", port: port))]) }
    func sayForTest(to key: DeviceKey, _ messages: [Message]) { for message in messages { up(key)?.wire.send(message) } }
}
