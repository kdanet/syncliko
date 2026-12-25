import Foundation
import Network
import Testing
@testable import SynclikoNetwork

/// Rare or hostile situations, some with a member played by the test.
@Suite(.serialized) struct NetworkEdgeTests {
    // MARK: - Networks

    /// Whoever was away when a device left hears of it from that device.
    @Test func leavingIsToldLater() async throws {
        let (a, b) = try await (TestDevice("A"), TestDevice("B"))
        try await pair(a, b)
        try await a.sees(1)
        try await b.sees(1)
        await a.node.stop()
        try await b.sees(0)
        try await b.node.leave()
        #expect(await b.node.status().networks.isEmpty)
        let again = try await TestDevice(restarted: a)
        try await again.until("alone") { $0.devices.isEmpty }
        // And back again.
        try await pair(again, b)
        try await again.sees(1)
        try await b.sees(1)
        await again.stop()
        await b.stop()
    }

    /// The connection breaks right after the pairing, and the app is restarted: the new device goes back for the statements.
    @Test func aPairingCutShortIsFinishedLater() async throws {
        let (a, b) = try await (TestDevice("A"), TestDevice("B"))
        await b.node.join(.invite(try await a.node.openPairing().url))
        _ = try await (a.digits(), b.digits())
        await a.node.answer(true)
        try await b.waitForYes()
        await b.node.answerAndHangUp()
        try await a.paired()
        try await b.paired()
        await b.node.stop()
        let again = try await TestDevice(restarted: b)
        #expect(await again.node.status().devices.isEmpty)
        try await again.sees(1)
        try await a.sees(1)
        #expect(await again.node.promising.isEmpty)
        await a.stop()
        await again.stop()
    }

    /// The other side never got our yes: no use in calling it for ever.
    @Test func aBrokenPromiseIsForgotten() async throws {
        let (a, b) = try await (TestDevice("A"), TestDevice("B"))
        await b.node.promiseForTest(by: a.key, at: await a.node.port)
        #expect(try await b.failure() == .lost)
        #expect(await b.node.promising.isEmpty)
        #expect(await b.node.networks.isEmpty)
        #expect(await b.node.dials.isEmpty)
        await a.stop()
        await b.stop()
    }

    /// Where we may remove a device we do, whatever happens in another network.
    @Test func aRemovalInOneNetworkDoesNotDependOnAnother() async throws {
        let (me, boss, lost) = try (NetworkIdentity.generate(), NetworkIdentity.generate(), NetworkIdentity.generate())
        var work = try DeviceNetwork(startedBy: boss.signer, name: "Boss", os: "")
        _ = try work.add(boss.signer, spki: me.signer.spki, role: .limited, name: "Me", os: "")
        _ = try work.add(boss.signer, spki: lost.signer.spki, role: .full, name: "Lost", os: "")
        var home = try DeviceNetwork(startedBy: me.signer, name: "Me", os: "")
        _ = try home.add(me.signer, spki: lost.signer.spki, role: .full, name: "Lost", os: "")
        for networks in [[work, home], [home, work]] {
            let device = try await TestDevice("Me", identity: me, networks: networks)
            await #expect(throws: NetworkNode.Failure.notAllowed) { try await device.node.remove([lost.key]) }
            #expect(await device.node.network(home.id)?.role(lost.key) == nil)
            #expect(await device.node.network(work.id)?.role(lost.key) == .full)
            await device.stop()
        }
        // A network we left ourselves is left alone.
        var left = try DeviceNetwork(startedBy: me.signer, name: "Me", os: "")
        _ = try left.add(me.signer, spki: lost.signer.spki, role: .full, name: "Lost", os: "")
        _ = try left.remove(me.signer, [me.key])
        let device = try await TestDevice("Me", identity: me, networks: [left, home])
        try await device.node.remove([lost.key])
        #expect(await device.node.network(left.id)?.role(lost.key) == .full)
        #expect(await device.node.network(home.id)?.role(lost.key) == nil)
        await device.stop()
    }

    @Test func aNewNetworkStartsFromTheWallClock() async throws {
        let a = try await TestDevice("A")
        let far = Clock.wall + 1_000_000_000
        await a.node.learnForTest(far)
        await a.copy("alt")
        #expect(await a.node.order.highest > far)
        await a.node.startOver()
        #expect(await a.node.current() == nil)
        await a.copy("neu")
        #expect(await a.node.order.highest < far)
        await a.stop()
    }

    // MARK: - Connections

    @Test func twoThatCallEachOtherEndUpWithOneConnection() async throws {
        let (a, b) = try await (TestDevice("A"), TestDevice("B"))
        try await pair(a, b)
        try await a.sees(1)
        try await b.sees(1)
        for i in 0..<5 {
            await a.node.setDevice(b.key, on: false)
            try await a.sees(0)
            await a.node.setDevice(b.key, on: true)
            await a.node.wake()
            await b.node.wake()
            try await a.sees(1)
            try await b.sees(1)
            try await Task.sleep(for: .milliseconds(400))
            await a.copy("раз \(i)")
            try await b.gets("раз \(i)")
            #expect(await a.node.countForTest == 1)
        }
        await a.stop()
        await b.stop()
    }

    /// A call that was on its way when we said goodbye must not connect us again: the other side would think we are awake.
    @Test func aCallUnderWayEndsWithTheGoodbye() async throws {
        let (a, b) = try await (TestDevice("A"), TestDevice("B"))
        try await pair(a, b)
        try await a.sees(1)
        try await b.sees(1)
        // Said right after the hello. Without it A could never call back.
        while await a.node.known[b.key]?.endpoints.isEmpty != false { try await Task.sleep(for: .milliseconds(20)) }
        await a.node.callAndSleepForTest(b.key, at: await b.node.port)
        try await Task.sleep(for: .seconds(2))
        #expect(await a.node.countForTest == 0)
        #expect(await b.node.countForTest == 0)
        await a.node.wake()
        try await a.sees(1)
        await a.stop()
        await b.stop()
    }

    /// What strangers say about themselves is not remembered, and doesn't keep us busy.
    @Test func strangersLeaveNoTrace() async throws {
        let a = try await TestDevice("A")
        for message in [Message.error("busy", ""), .bye(Reason(reason: "sleep"))] {
            let call = try #require(try await Call(a, as: .generate()))
            call.wire.post(message)
            try await call.events.wait("the end") { if case .closed = $0 { () } else { nil } }
        }
        #expect(await a.node.dials.isEmpty)
        await a.stop()
    }

    /// A stranger that asks and never reads the answers.
    @Test func answersDoNotPileUp() async throws {
        let a = try await TestDevice("A")
        let queue = DispatchQueue(label: "call")
        let port = try #require(NWEndpoint.Port(rawValue: await a.node.port))
        let parameters = try Secure.parameters(.generate(), expected: a.key, queue: queue)
        let connection = NWConnection(host: "127.0.0.1", port: port, using: parameters)
        connection.start(queue: queue)
        // Pings without a header, each answered with an error.
        var pings = Data()
        for _ in 0..<100_000 { pings.append(contentsOf: [0x20, 0, 0, 0, 0, 0, 0, 0, 0]) }
        connection.send(content: pings, completion: .contentProcessed { _ in })
        var most = 0
        for _ in 0..<60 {
            most = max(most, await a.node.backlogForTest)
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(most > 0 && most <= 256)
        connection.cancel()
        await a.stop()
    }

    /// A removed device is known for good. It may call, but not fill our memory.
    @Test func aKnownDeviceHasLimitsToo() async throws {
        let (me, peer) = try (NetworkIdentity.generate(), NetworkIdentity.generate())
        var network = try DeviceNetwork(startedBy: me.signer, name: "A", os: "")
        _ = try network.add(me.signer, spki: peer.signer.spki, role: .full, name: "B", os: "")
        _ = try network.remove(me.signer, [peer.key])
        let a = try await TestDevice("A", identity: me, networks: [network])
        var calls: [Call] = []
        for _ in 0..<12 { if let call = try await Call(a, as: peer) { calls.append(call) } }
        // The last ones may still be arriving on a busy machine.
        for _ in 0..<100 where await a.node.countForTest < 8 { try await Task.sleep(for: .milliseconds(50)) }
        try await Task.sleep(for: .milliseconds(500))
        #expect(await a.node.countForTest == 8)
        let call = try #require(calls.first)
        call.wire.post(.netState(NetState(nets: [NetSummary(count: 0, digest: "", net: network.id.description)])))
        let padding = String(repeating: "x", count: 60_000)
        for i in 0..<350 {
            let bytes = Data("[\"later\",\"\(network.id)\",\"\(peer.key)\",\"\(network.id)\",\"\(i)\(padding)\"]".utf8)
            call.wire.post(.netStatement(NetStatement(sig: "AA"), bytes))
        }
        call.wire.post(.ping(Ping(t: 1)))
        try await call.events.wait("an answer to the last one") { if case .message(.pong, _) = $0 { () } else { nil } }
        let size = await a.node.inboxForTest
        #expect(size > 1_000_000 && size <= 16 * 1_048_576)
        for call in calls { call.end() }
        await a.stop()
    }

    /// More addresses than one header can hold.
    @Test func manyAddressesGoInPieces() async throws {
        let (me, peer) = try (NetworkIdentity.generate(), NetworkIdentity.generate())
        var network = try DeviceNetwork(startedBy: me.signer, name: "A", os: "")
        _ = try network.add(me.signer, spki: peer.signer.spki, role: .full, name: "B", os: "")
        var known: [DeviceKey: SavedState.Known] = [:]
        for i in 0..<40 {
            let other = Signer()
            _ = try network.add(me.signer, spki: other.spki, role: .full, name: "D\(i)", os: "")
            // Nobody is there: a port on this machine that is hardly ever used.
            known[other.key] = .init(name: "D\(i)", endpoints: (0..<8).map { Endpoint(host: "127.0.0.1", kind: String(repeating: "x", count: 240) + "\($0)", port: 1) })
        }
        let a = try await TestDevice("A", identity: me, networks: [network], known: known)
        let call = try #require(try await Call(a, as: peer))
        try await call.join(network)
        var got = 0
        while got < 41 {
            got += try await call.events.wait("addresses") {
                guard case .message(.peers(let peers), let header) = $0 else { return nil }
                #expect(header.count <= 65_536)
                return peers.peers.count
            }
        }
        #expect(got == 41)
        call.end()
        await a.stop()
    }

    /// The clock says that we slept, but nobody told us, and the connections look alive.
    @Test func aLongSleepNobodyToldUsAbout() async throws {
        let (a, b) = try await (TestDevice("A"), TestDevice("B"))
        try await pair(a, b)
        try await a.sees(1)
        await a.node.setContactForTest(hoursAgo: 3, heard: 0)
        await a.node.wake()
        #expect(await a.node.holdUntil == 0, "a connection that works")
        await a.node.setContactForTest(hoursAgo: 3, heard: 2)
        await a.node.wake()
        #expect(await a.node.holdUntil != 0)
        await a.stop()
        await b.stop()
    }

    /// After waiting for news about removals only what is still fresh goes out.
    @Test func anOldCopyIsNotSentAfterWaiting() async throws {
        let (a, b) = try await (TestDevice("A"), TestDevice("B"))
        try await pair(a, b)
        try await a.sees(1)
        try await b.sees(1)
        await a.node.holdForTest("вчерашнее", age: 200_000)
        try await Task.sleep(for: .milliseconds(1_500))
        #expect(await a.node.holdUntil == 0)
        await a.copy("новое")
        try await b.log.wait("the new one") { event -> Void? in
            guard case .clip(let clip, _, _) = event else { return nil }
            #expect(clip.text == "новое")
            return ()
        }
        #expect(Clock.running > 1 << 40, "a copy older than the last start of the Mac must not look fresh")
        await a.stop()
        await b.stop()
    }

    // MARK: - Pairing

    @Test func closingAnInviteLeavesALaterOneOpen() async throws {
        let (a, b) = try await (TestDevice("A"), TestDevice("B"))
        let first = try await a.node.openPairing()
        let second = try await a.node.openPairing()
        await a.node.closePairing(first)
        await b.node.join(.invite(second.url))
        #expect(try await a.digits() == b.digits())
        await a.node.closePairing(second)
        #expect(try await b.failure() == .declined)
        await a.stop()
        await b.stop()
    }

    // MARK: - Clips

    /// A limited device can't change the order of copies, speak for others, or say where they are.
    @Test func aLimitedDeviceHasNoSay() async throws {
        let (mac, pc, vps) = try await (TestDevice("Mac"), TestDevice("PC"), TestDevice("vps", headless: true))
        try await pair(mac, pc)
        try await pair(mac, vps)
        try await mac.sees(2)
        try await vps.until("connected to the Mac") { $0.devices.contains { $0.name == "Mac" && $0.link != .away } }
        #expect(await mac.node.copy(.text("nur für dich"), only: [vps.key]) == 1)
        try await vps.gets("nur für dich")
        var header = try #require(await vps.node.current()).header
        header.stamp = ClipOrder.maxStamp
        let place = await mac.node.known[pc.key]?.endpoints
        await vps.node.sayForTest(to: mac.key, [
            .clip(header, Data()),
            .peers(Peers(peers: [Peer(endpoints: [Endpoint(host: "192.0.2.1", kind: "lan", port: 9)], key: pc.key.description, name: "x", seen: .max)])),
            .ack(Ack(device: pc.key.description, id: "forged")),
        ])
        #expect(try await mac.log.wait("the receipt") { if case .delivered(id: "forged", let to) = $0 { to } else { nil } } == "vps")
        #expect(await mac.node.order.highest < ClipOrder.maxStamp / 2)
        #expect(await mac.node.known[pc.key]?.endpoints == place)
        await mac.copy("для всех")
        try await pc.gets("для всех")
        for i in 0..<4 { await vps.copy("\(i)") }
        try await mac.log.wait("the last offer") { if case .offered(let clip, _) = $0, clip.text == "3" { () } else { nil } }
        #expect(await mac.node.kept.contains { $0.clip.text == "для всех" }, "its offers don't push out what others may still fetch")
        for device in [mac, pc, vps] { await device.stop() }
    }

    /// Paused, a device gives nothing away without its user.
    @Test func aPausedDeviceDoesNotAnswer() async throws {
        let (a, b) = try await (TestDevice("A"), TestDevice("B"))
        try await pair(a, b)
        try await a.sees(1)
        try await b.sees(1)
        await a.node.setMode(.paused)
        await a.copy("в паузе")
        #expect(await b.node.ask())
        #expect(try await b.log.wait("a no") { if case .refused(let why) = $0 { why } else { nil } } == "paused")
        #expect(await b.node.current() == nil)
        await a.stop()
        await b.stop()
    }

    /// The clocks of two networks meet only in us. A copy made in one must still beat what came before it from the other.
    @Test func otherNetworksHearOfAHigherStamp() async throws {
        let (me, one, two) = try (NetworkIdentity.generate(), NetworkIdentity.generate(), NetworkIdentity.generate())
        var home = try DeviceNetwork(startedBy: me.signer, name: "Me", os: "")
        _ = try home.add(me.signer, spki: one.signer.spki, role: .full, name: "One", os: "")
        var work = try DeviceNetwork(startedBy: me.signer, name: "Me", os: "")
        _ = try work.add(me.signer, spki: two.signer.spki, role: .full, name: "Two", os: "")
        let device = try await TestDevice("Me", identity: me, networks: [home, work])
        let place = SavedState.Known(endpoints: [Endpoint(host: "127.0.0.1", kind: "lan", port: await device.node.port)])
        let a = try await TestDevice("One", identity: one, networks: [home], known: [me.key: place])
        let b = try await TestDevice("Two", identity: two, networks: [work], known: [me.key: place])
        try await device.sees(2)
        try await a.sees(1)
        try await b.sees(1)
        let far = Clock.wall + 3_600_000 // its clock is fast
        await a.node.learnForTest(far)
        await a.copy("дома")
        try await device.gets("дома")
        // The news is one hello behind the clip.
        try await Task.sleep(for: .milliseconds(500))
        #expect(await b.node.order.highest > far)
        #expect(await b.node.current() == nil, "only the stamp, not the copy")
        await b.copy("на работе")
        try await device.gets("на работе")
        for device in [device, a, b] { await device.stop() }
    }

    /// Our hello tells everybody the id of the current copy. Whoever is in another network can't fetch it with that.
    @Test func aCopyStaysInItsNetwork() async throws {
        let (me, one, two) = try (NetworkIdentity.generate(), NetworkIdentity.generate(), NetworkIdentity.generate())
        var home = try DeviceNetwork(startedBy: me.signer, name: "Me", os: "")
        _ = try home.add(me.signer, spki: one.signer.spki, role: .full, name: "One", os: "")
        var work = try DeviceNetwork(startedBy: me.signer, name: "Me", os: "")
        _ = try work.add(me.signer, spki: two.signer.spki, role: .full, name: "Two", os: "")
        let device = try await TestDevice("Me", identity: me, networks: [home, work])
        let friend = try #require(try await Call(device, as: one)), colleague = try #require(try await Call(device, as: two))
        try await friend.join(home)
        try await colleague.join(work)
        let clip = NetworkClip.text("дома")
        var header = clip.header
        (header.net, header.origin, header.stamp) = (home.id.description, one.key.description, Clock.wall)
        friend.wire.send(header, clip.content, at: Clock.running)
        try await device.gets("дома")
        colleague.wire.post(.want(At(id: clip.id, offset: 0)))
        try await colleague.events.wait("a refusal") {
            if case .message(.clipChunk, _) = $0 { throw Missing(description: "it was handed out") }
            return if case .message(.error(let error), _) = $0, error.code == "gone" { () } else { nil }
        }
        // Whoever is in that network may have it.
        friend.wire.post(.want(At(id: clip.id, offset: 0)))
        try await friend.events.wait("the content") { if case .message(.clipChunk, _) = $0 { () } else { nil } }
        friend.end()
        colleague.end()
        await device.stop()
    }

    /// Two that connect at the same moment: when the second one gets our list, we don't know yet where the first one is.
    @Test func passesOnAddressesLearntLater() async throws {
        let (me, one, two, server) = try (NetworkIdentity.generate(), NetworkIdentity.generate(), NetworkIdentity.generate(), NetworkIdentity.generate())
        var network = try DeviceNetwork(startedBy: me.signer, name: "Me", os: "")
        for (i, other) in [one, two].enumerated() { _ = try network.add(me.signer, spki: other.signer.spki, role: .full, name: "\(i)", os: "") }
        _ = try network.add(me.signer, spki: server.signer.spki, role: .limited, name: "server", os: "")
        let device = try await TestDevice("Me", identity: me, networks: [network])
        var calls: [Call] = []
        for identity in [one, two, server] {
            let call = try #require(try await Call(device, as: identity))
            try await call.join(network)
            calls.append(call)
        }
        let place = Endpoint(host: "192.0.2.1", kind: "lan", port: 47833), key = one.key.description
        calls[0].wire.post(.peers(Peers(peers: [Peer(endpoints: [place], key: key, name: "0", os: "", seen: 1)])))
        try await calls[1].events.wait("where it is", seconds: 10) {
            if case .message(.peers(let news), _) = $0, news.peers.contains(where: { $0.key == key && $0.endpoints == [place] }) { () } else { nil }
        }
        calls[2].wire.post(.ping(Ping(t: 1)))
        try await calls[2].events.wait("nothing about it") {
            if case .message(.peers(let news), _) = $0, news.peers.contains(where: { $0.key == key }) { throw Missing(description: "a limited device was told") }
            return if case .message(.pong, _) = $0 { () } else { nil }
        }
        for call in calls { call.end() }
        await device.stop()
    }

    /// One device adds a server by its invite, and the others find it, too, without Bonjour.
    @Test func tellsTheOthersWhereANewDeviceIs() async throws {
        let (a, b, server) = try await (TestDevice("A"), TestDevice("B"), TestDevice("Server", headless: true))
        try await pair(a, b)
        try await b.sees(1)
        try await pair(server, a)
        try await b.sees(2)
        try await server.sees(2)
        // The same after it was removed: by then it isn't a stranger any more.
        try await a.node.remove([server.key])
        try await b.sees(1)
        try await server.sees(0)
        try await pair(server, a)
        try await b.sees(2)
        for device in [a, b, server] { await device.stop() }
    }

    /// Whoever sends a big clip hangs up in the middle: the rest comes from another that has it. A limited device can't get in between.
    @Test func aBigClipIsFetchedFromAnother() async throws {
        let (me, one, two, server) = try (NetworkIdentity.generate(), NetworkIdentity.generate(), NetworkIdentity.generate(), NetworkIdentity.generate())
        var network = try DeviceNetwork(startedBy: me.signer, name: "Me", os: "")
        for (i, other) in [one, two].enumerated() { _ = try network.add(me.signer, spki: other.signer.spki, role: .full, name: "\(i)", os: "") }
        _ = try network.add(me.signer, spki: server.signer.spki, role: .limited, name: "server", os: "")
        let device = try await TestDevice("Me", identity: me, networks: [network])
        func call(_ identity: NetworkIdentity) async throws -> Call {
            let call = try #require(try await Call(device, as: identity))
            try await call.join(network)
            return call
        }
        let (first, second, limited) = try await (call(one), call(two), call(server))
        let picture = image(700_000)
        func header(_ id: String, _ origin: NetworkIdentity, stamp: UInt64) -> ClipHeader {
            ClipHeader(createdAt: 0, id: id, kind: "image", mime: "image/png", net: network.id.description, origin: origin.key.description, sensitive: false,
                       sha256: hex(Hash.of(picture).data), size: UInt64(picture.count), stamp: stamp)
        }
        func wanted(_ call: Call) async throws -> At { try await call.events.wait("a wish") { if case .message(.want(let at), _) = $0 { at } else { nil } } }
        let clip = header("big", one, stamp: Clock.wall)
        first.wire.post(.clip(clip, Data()))
        #expect(try await wanted(first) == At(id: "big", offset: 0))
        limited.wire.post(.clip(header("other", server, stamp: ClipOrder.maxStamp), Data()))
        limited.wire.post(.ping(Ping(t: 1)))
        try await limited.events.wait("no wish") {
            if case .message(.want, _) = $0 { throw Missing(description: "a limited device came first") }
            return if case .message(.pong, _) = $0 { () } else { nil }
        }
        second.wire.post(.clip(clip, Data()))
        second.wire.post(.ping(Ping(t: 1)))
        try await second.events.wait("an answer") { if case .message(.pong, _) = $0 { () } else { nil } }
        first.wire.post(.clipChunk(At(id: "big", offset: 0), picture.prefix(262_144)))
        first.end()
        #expect(try await wanted(second) == At(id: "big", offset: 262_144))
        second.wire.queue.async { second.wire.stream("big", picture, from: 262_144) }
        #expect(try await device.getsImage().content == picture)
        second.end()
        limited.end()
        await device.stop()
    }

    // MARK: - Files

    /// Given up while the sender was away: it must not come all the same when it's back.
    @Test func aRefusedFileStaysAway() async throws {
        let (a, b) = try await (TestDevice("A"), TestDevice("B"))
        try await pair(a, b)
        try await a.sees(1)
        try await b.sees(1)
        let file = a.folder.appending(path: "big.bin")
        try Data(count: 60_000_000).write(to: file)
        let id = try await a.node.sendFile(file, to: b.key)
        try await b.log.wait("a part") { if case .file(let t) = $0, t.bytes > 1_000_000 { () } else { nil } }
        await b.node.setDevice(a.key, on: false)
        await b.node.cancelFile(id)
        await b.node.setDevice(a.key, on: true)
        await #expect(throws: NetworkTransfer.Failure.cancelled) { try await a.file() }

        // And one that is half here when we stop leaves nothing behind.
        _ = try await a.node.sendFile(file, to: b.key)
        try await b.log.wait("a part") { if case .file(let t) = $0, t.id != id, t.bytes > 1_000_000 { () } else { nil } }
        let received = b.configuration.received.path(percentEncoded: false)
        #expect(try FileManager.default.contentsOfDirectory(atPath: received).count == 1)
        await b.node.stop()
        #expect(try FileManager.default.contentsOfDirectory(atPath: received).isEmpty)
        await a.stop()
        await b.stop()
    }
}

extension TestDevice {
    /// The other side has agreed; its yes is here.
    func waitForYes() async throws {
        for _ in 0..<200 {
            if await node.hasHeardYes { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw Missing(description: "no yes")
    }
}

extension Call {
    /// Compares statements, of which both have the same, and says hello.
    func join(_ network: DeviceNetwork) async throws {
        wire.post(.netState(NetState(nets: [NetSummary(count: UInt32(network.count), digest: network.digest.description, net: network.id.description)])))
        wire.post(.hello(Hello(mode: "auto", now: Clock.wall, protocolVersion: 2, run: "test", seq: 1)))
        try await events.wait("its hello") { if case .message(.hello, _) = $0 { () } else { nil } }
    }
}

extension NetworkNode {
    var hasHeardYes: Bool { conns.values.contains { $0.pairing?.heardYes == true } }
    var countForTest: Int { conns.count }
    var backlogForTest: Int { conns.values.map(\.wire.backlog).max() ?? 0 }
    var inboxForTest: Int { conns.values.map { $0.sync.inbox.reduce(0) { $0 + $1.bytes.count } }.max() ?? 0 }

    func callAndSleepForTest(_ other: DeviceKey, at port: UInt16) async {
        dials[other] = Dial(isBusy: true)
        dial(.member(other), other, [.address(Endpoint(host: "127.0.0.1", kind: "lan", port: port))])
        await sleep()
    }

    func learnForTest(_ stamp: UInt64) { _ = order.learn(stamp) }

    func answerAndHangUp() {
        answer(true)
        for conn in conns.values { drop(conn) }
    }

    /// As if it had let us into a network that it doesn't know.
    func promiseForTest(by other: DeviceKey, at port: UInt16) {
        let net = Hash.random()
        networks.append(DeviceNetwork(id: net))
        known[other] = .init(endpoints: [Endpoint(host: "127.0.0.1", kind: "lan", port: port)], promised: net.description)
        hurry()
    }

    func setContactForTest(hoursAgo: UInt64, heard: UInt64) {
        lastContact = Clock.running - hoursAgo * 3_600_000
        for conn in conns.values { conn.wire.heard = Clock.running - heard * 3_600_000 }
    }

    /// A copy made `age` ms ago that waits for news about removals.
    func holdForTest(_ text: String, age: UInt64) {
        var clip = NetworkClip.text(text)
        clip.header.origin = key.description
        clip.header.stamp = order.highest
        held = Held(clip: clip, nets: networks.map(\.id), at: Clock.running - age, isOwn: true)
        holdUntil = Clock.running + 200
        hurry()
    }
}
