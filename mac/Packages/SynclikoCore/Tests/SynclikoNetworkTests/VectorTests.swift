import Foundation
import Testing
@testable import SynclikoNetwork

/// protocol/network-vectors.json, which every implementation is held to.
@Suite struct NetworkVectorTests {
    struct Vectors: Decodable, Sendable {
        struct Case: Decodable, Sendable {
            struct Signed: Decodable, Sendable { let id, payload, signature: String; let kept: Bool }
            let name, network, digest: String
            let members: [String: String]
            let statements: [Signed]
        }
        struct Pair: Decodable, Sendable {
            let how: UInt8
            let joiner, inviter, joinerNonce, inviterNonce, token, startHeader, answerHeader, commit, transcript, digits, joinerProof, inviterProof: String
        }
        struct Invite: Decodable, Sendable { let url, key, token: String; let port: UInt16; let hosts: [String] }
        struct Link: Decodable, Sendable { let text: String; let isLink: Bool }
        let protocolVersion: Int
        let networks: [Case]
        let pairing: [Pair]
        let invites: [Invite]
        let links: [Link]
    }

    let vectors: Vectors

    init() throws {
        vectors = try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: repository.appending(path: "protocol/network-vectors.json")))
    }

    static func members(_ network: DeviceNetwork) -> [String: String] {
        Dictionary(uniqueKeysWithValues: network.members.values.map { ($0.name, $0.role.name) })
    }

    @Test func networks() throws {
        #expect(vectors.protocolVersion == NetworkProtocol.version && vectors.networks.count >= 24)
        for v in vectors.networks {
            let all = try v.statements.map { signed in
                let (bytes, signature) = try (#require(unb64(signed.payload)), #require(unb64(signed.signature)))
                return try #require(Statement(bytes: bytes, signature: signature))
            }
            #expect(all.map(\.id.description) == v.statements.map(\.id))
            let id = try #require(Hash(v.network))
            for order in [all, all.reversed()] {
                var network = DeviceNetwork(id: id)
                _ = network.take(order)
                #expect(Self.members(network) == v.members, "\(v.name)")
                #expect(network.digest.description == v.digest, "\(v.name)")
                #expect(Set(network.statements.map(\.id.description)) == Set(v.statements.filter(\.kept).map(\.id)), "\(v.name)")
            }
            // One by one, in a bad order.
            var network = DeviceNetwork(id: id)
            for statement in all.reversed() + all + all { _ = network.take([statement]) }
            #expect(Self.members(network) == v.members, "\(v.name)")
        }
    }

    @Test func pairing() throws {
        #expect(vectors.pairing.count == 2)
        for v in vectors.pairing {
            let how = try #require(PairingMethod(rawValue: v.how))
            let (joiner, inviter) = try (#require(DeviceKey(v.joiner)), #require(DeviceKey(v.inviter)))
            let (nj, ni) = try (#require(Hash(v.joinerNonce)), #require(Hash(v.inviterNonce)))
            let token = try #require(unb64(v.token))
            #expect(PairingMath.commit(joiner: joiner, inviter: inviter, nonce: nj).description == v.commit)
            let transcript = PairingMath.transcript(
                how, joiner: joiner, inviter: inviter, start: Data(v.startHeader.utf8), answer: Data(v.answerHeader.utf8), joinerNonce: nj, inviterNonce: ni
            )
            #expect(transcript.description == v.transcript)
            #expect(PairingMath.digits(transcript) == v.digits)
            #expect(PairingMath.joinerProof(token, transcript).description == v.joinerProof)
            #expect(PairingMath.inviterProof(token, transcript).description == v.inviterProof)
            #expect(PairingMath.inviterProof(token, transcript).matches(unb64(v.inviterProof)))
            #expect(!PairingMath.inviterProof(token, transcript).matches(unb64(v.joinerProof)))
            #expect(!PairingMath.inviterProof(token, transcript).matches(Data()))
        }
    }

    @Test func invites() throws {
        for v in vectors.invites {
            let invite = try #require(NetworkInvite(v.url))
            #expect(invite.key.description == v.key && invite.port == v.port && invite.hosts == v.hosts && b64(invite.token) == v.token)
            #expect(invite.url == v.url)
        }
        for bad in ["", "syncliko://pair/", "syncliko://pair/AAAA", "https://a.example", vectors.invites[0].url + "A", String(vectors.invites[0].url.dropLast(2))] {
            #expect(NetworkInvite(bad) == nil, "\(bad)")
        }
    }

    @Test func links() { for v in vectors.links { #expect(isLink(v.text) == v.isLink, "\(v.text)") } }
}

@Suite struct NetworkRuleTests {
    private func copy(_ network: DeviceNetwork) -> DeviceNetwork {
        var out = DeviceNetwork(id: network.id)
        _ = out.take(network.statements)
        return out
    }

    @Test func aFullNetworkStillRemoves() throws {
        let (mac, old, x) = (Signer(), Signer(), Signer())
        var network = try DeviceNetwork(startedBy: mac, name: "Mac", os: "")
        _ = try network.add(mac, spki: old.spki, role: .full, name: "Old", os: "")
        while !network.isFull { _ = try network.add(mac, spki: x.spki, role: .limited, name: "X", os: "") }
        var other = copy(network)
        _ = try network.remove(mac, [old.key])
        #expect(throws: DeviceNetwork.Refused.full) { try network.add(mac, spki: x.spki, role: .full, name: "Y", os: "") }
        // The other devices hear of it, and so does this one after a restart.
        #expect(other.take(network.statements).count == 1)
        for network in [other, copy(network)] { #expect(network.role(old.key) == nil) }
    }

    @Test func aNetworkMadeWithTheAPI() throws {
        let (mac, phone, pc, x, y) = (Signer(), Signer(), Signer(), Signer(), Signer())
        var onMac = try DeviceNetwork(startedBy: mac, name: "Mac \"mini\" a/b", os: "macos")
        _ = try onMac.add(mac, spki: phone.spki, role: .full, name: "Pixel", os: "android")
        var onPhone = copy(onMac)
        _ = try onPhone.add(phone, spki: pc.spki, role: .full, name: "PC", os: "linux")
        var onPC = copy(onPhone)
        // The PC shows the Mac, which has never heard of it, why it belongs.
        _ = onMac.take(onPC.proof(of: pc.key, to: mac.key))
        #expect(onMac.role(pc.key) == .full)
        // The phone is stolen and adds a laptop, which adds another one and is hidden by a removal.
        _ = try onPhone.add(phone, spki: x.spki, role: .full, name: "X", os: "?")
        var onX = copy(onPhone)
        let hidden = try onX.add(x, spki: y.spki, role: .full, name: "Y", os: "?")
        _ = onPC.take(onPhone.statements)
        let removal = try onPC.remove(pc, [phone.key, x.key])
        _ = onPC.take(onX.statements.filter { $0.id == hidden })
        #expect(NetworkVectorTests.members(onPC).keys.sorted() == ["Mac 'mini' a/b", "PC"])
        #expect(onPC.removedBy(phone.key) == pc.key)
        // Told to the phone, it knows that it's out, and by whom.
        #expect(onPC.proof(of: pc.key, to: phone.key).contains { $0.id == removal })
        #expect(onPhone.role(phone.key) == .full)
        _ = onPhone.take(onPC.proof(of: pc.key, to: phone.key))
        #expect(onPhone.role(phone.key) == nil)
        #expect(throws: DeviceNetwork.Refused.notAllowed) { try onPhone.add(phone, spki: y.spki, role: .full, name: "Y", os: "?") }
        // A changed byte isn't signed.
        let statement = try #require(onPC.statements.first { $0.id == removal })
        var bytes = statement.bytes
        bytes[bytes.count - 5] ^= 1
        let forged = try #require(Statement(bytes: bytes, signature: statement.signature))
        let taken = onMac.take([forged])
        #expect(taken.isEmpty)
    }

    @Test func aLimitedDeviceChangesNothingButCanLeave() throws {
        let (mac, vps) = (Signer(), Signer())
        var network = try DeviceNetwork(startedBy: mac, name: "Mac", os: "macos")
        _ = try network.add(mac, spki: vps.spki, role: .limited, name: "vps", os: "linux")
        #expect(throws: DeviceNetwork.Refused.notAllowed) { try network.add(vps, spki: Signer().spki, role: .full, name: "X", os: "") }
        #expect(throws: DeviceNetwork.Refused.notAllowed) { try network.remove(vps, [mac.key]) }
        _ = try network.remove(vps, [vps.key])
        #expect(NetworkVectorTests.members(network) == ["Mac": "full"])
    }

    @Test func orphansCanBeTakenBack() throws {
        let (mac, phone, pc) = (Signer(), Signer(), Signer())
        var network = try DeviceNetwork(startedBy: mac, name: "Mac", os: "macos")
        _ = try network.add(mac, spki: phone.spki, role: .full, name: "Pixel", os: "android")
        _ = try network.remove(mac, [phone.key])
        // Added by the phone before it heard, unknown to the Mac when it signed.
        let via = try #require(network.statements.first { $0.isAdd }).id
        _ = network.take([try Statement.add(phone, net: network.id, via: via, spki: pc.spki, role: .full, after: [], name: "PC", os: "linux")])
        #expect(network.orphans.map(\.name) == ["PC"] && network.orphans.first?.addedBy == phone.key)
        _ = try network.add(mac, spki: pc.spki, role: .full, name: "PC", os: "linux")
        #expect(network.orphans.isEmpty && network.role(pc.key) == .full)
    }

    @Test func theOrderOfClips() throws {
        let hour: UInt64 = 3_600_000
        var (mac, phone, pc) = (ClipOrder(), ClipOrder(), ClipOrder())
        _ = pc.copied("X", origin: "pc", wall: 5 * hour, running: 1_000) // its clock is five hours ahead
        let y = phone.copied("Y", origin: "phone", wall: 60_000, running: 60_000)
        // #expect can't call what changes its subject.
        func check(_ result: Bool, _ comment: Comment? = nil, at place: SourceLocation = #_sourceLocation) { #expect(result, comment, sourceLocation: place) }
        check(mac.received(y, origin: "phone", id: "Y", age: 0, running: 60_000))
        let (a, b) = (phone.current(61_000), pc.current(61_000))
        check(phone.learn(pc.highest) && pc.learn(phone.highest))
        let settled = phone.settle(b, 61_000)
        let raised = try #require(settled)
        check(pc.settle(a, 61_000) == nil)
        check(pc.received(raised, origin: "phone", id: "Y", age: 1_000, running: 61_000))
        check(mac.learn(phone.highest)) // told at once
        let w = mac.copied("W", origin: "mac", wall: 70_000, running: 70_000)
        check(phone.received(w, origin: "mac", id: "W", age: 0, running: 70_000) && pc.received(w, origin: "mac", id: "W", age: 0, running: 70_000))
        check(!mac.received(y, origin: "phone", id: "Y", age: 0, running: 70_000), "an old copy that arrives late goes to Recent only")
        check(!mac.learn(.max))
        check(phone.received(w + 1, origin: "z", id: "V", age: .max, running: 70_000))
    }
}

@Suite struct NetworkFormatTests {
    @Test func statementsAreReadOneWay() {
        func read(_ text: String) -> [String]? { Statement.strings(Data(text.utf8)) }
        #expect(read(#" [ "a" , "б/" ] "#) == ["a", "б/"])
        #expect(read("[]") == [])
        for bad in [#"["a",]"#, #"["a"] x"#, #"["a\/"]"#, #"["a""#, #"["a" "b"]"#, #"[1]"#, "[\"a\n\"]", "\u{FEFF}[]", "", #"["a"]]"#] { #expect(read(bad) == nil, "\(bad)") }
        #expect(Statement.strings(Data([0x5B, 0x22, 0xFF, 0x22, 0x5D])) == nil)
    }

    @Test func base64IsStrict() {
        #expect(unb64("_-8") == Data([0xFF, 0xEF]))
        for bad in ["/+8", "_-8=", "_-9", "a", "a b"] { #expect(unb64(bad) == nil, "\(bad)") }
        #expect(Hash("AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE")?.data == Data(repeating: 1, count: 32))
        #expect(Hash("AQEB") == nil)
    }

    @Test func names() {
        #expect(cleanName("  Мак \"mini\" \\ \u{7} ") == "Мак 'mini' / ")
        #expect(cleanName(" \n") == "?")
        #expect(cleanName(String(repeating: "я", count: 40)).utf8.count == 64)
        #expect(safeName("../../etc/passwd") == "_.._etc_passwd")
        #expect(safeName("...") == "file" && safeName("con.txt") == "_con.txt" && safeName("a:b?.txt ") == "a_b_.txt")
        let long = safeName(String(repeating: "ж", count: 300) + ".jpeg")
        #expect(long.utf8.count <= 200 && long.hasSuffix("ж.jpeg"))
    }

    @Test func missingAndUnknownFields() throws {
        let hello = try JSONDecoder().decode(Hello.self, from: Data(#"{"seq":18446744073709551615,"later":[1],"os":"plan9"}"#.utf8))
        #expect(hello.seq == .max && hello.os == "plan9" && hello.deviceName.isEmpty && hello.current == nil)
        let message = Message.clip(NetworkClip.text("a\r\nb").header, Data("a\nb".utf8))
        #expect(try Message(message.frame) == message)
        #expect(throws: Message.BadFrame.unknownType(0x66)) { try Message(.init(rawType: 0x66, header: Data())) }
        #expect(throws: Message.BadFrame.header(0x01)) { try Message(.init(rawType: 0x01, header: Data("[".utf8))) }
        #expect(String(decoding: Message.ack(Ack(device: "a/b", id: "c")).frame.header, as: UTF8.self) == #"{"device":"a/b","id":"c"}"#)
    }

    @Test func text() {
        #expect(wireText("a\r\nb\rc\n") == "a\nb\nc\n")
        #expect(NetworkClip.text("a\nb").echo == NetworkClip.text("a\r\nb\r\n\n").echo && NetworkClip.text("a\n\nb").echo != NetworkClip.text("a\nb").echo)
        #expect(NetworkClip.text("\n").echo == Hash.of(Data()))
        #expect(NetworkClip.text(" https://a.example ").kind == "url")
        #expect(!isLink("https://a.example /x") && !isLink(String(repeating: "a", count: 40_000)))
    }

    @Test func addresses() {
        #expect(NetworkAddress("::ffff:100.101.1.2")?.isOverlay == true)
        #expect(NetworkAddress("fd7a:115c:a1e0::1")?.isOverlay == true)
        #expect(NetworkAddress("192.168.1.2")?.isOverlay == false)
        #expect(NetworkAddress("fe80::1%en0")?.isLinkLocal == true)
        #expect(NetworkAddress("mac.local") == nil)
    }

    @Test func discoveryRecords() {
        let (net, key) = (Hash.random(), Signer().key)
        let record = Discovery.record([net], instance: "abc", pairing: ("Мак", key))
        let found = Discovery.read("abc", .service(name: "abc", type: NetworkProtocol.bonjourType, domain: "local.", interface: nil), record)
        #expect(found.tags == [Discovery.tag(net, "abc")] && found.tags[0].count == 12 && found.pairing == "Мак" && found.key == key)
        let closed = Discovery.read("abc", found.place, Discovery.record([], instance: "abc", pairing: nil))
        #expect(closed.tags.isEmpty && closed.pairing == nil && closed.key == nil)
    }

    @Test func identities() throws {
        let identity = try NetworkIdentity.generate()
        let certificate = try #require(SecCertificateCreateWithData(nil, identity.certificate as CFData))
        #expect(Secure.spki(of: certificate) == identity.signer.spki)
        let data = try identity.exported()
        #expect(try NetworkIdentity(exported: data)?.key == identity.key)
        #expect(try NetworkIdentity(exported: data, machine: "another") == nil)
        #expect(throws: IdentityError.self) { try NetworkIdentity(exported: Data("{}".utf8)) }
        #expect(PublicKey.verify(spki: identity.signer.spki, message: Data("a".utf8), signature: try identity.signer.sign(Data("a".utf8))))
        #expect(!PublicKey.verify(spki: identity.signer.spki, message: Data("b".utf8), signature: try identity.signer.sign(Data("a".utf8))))
    }

    /// Writes to the login keychain, so only when asked to: SYNCLIKO_TEST_KEYCHAIN=1.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SYNCLIKO_TEST_KEYCHAIN"] != nil)) func keychain() throws {
        let store = NetworkKeychainStore(service: "com.syncliko.tests.\(UUID().uuidString)")
        defer { store.delete() }
        #expect(try store.load() == nil)
        let key = try store.loadOrCreate().key
        #expect(try store.loadOrCreate().key == key)
    }
}
