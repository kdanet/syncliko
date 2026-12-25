import Foundation

/// How two devices are told that they mean each other. It comes from what the user did, never from the peer.
enum PairingMethod: UInt8, Sendable {
    /// One shows a code or an invite, the other scans or pastes it.
    case invite = 0
    /// Both users pick the other device and compare digits.
    case compare = 1
    var name: String { self == .invite ? "invite" : "compare" }
}

/// The calculations of a pairing (§5): both sides commit to random numbers before revealing them, so nobody can search for a key that
/// yields a wanted code.
enum PairingMath {
    static func commit(joiner: DeviceKey, inviter: DeviceKey, nonce: Hash) -> Hash {
        .of(Data("commit".utf8), joiner.hash.data, inviter.hash.data, nonce.data)
    }

    /// Everything both sides have seen. `start` and `answer` are the headers as sent.
    static func transcript(_ how: PairingMethod, joiner: DeviceKey, inviter: DeviceKey, start: Data, answer: Data, joinerNonce: Hash, inviterNonce: Hash) -> Hash {
        .of(
            Data("syncliko-pair-2".utf8), Data([how.rawValue]), joiner.hash.data, inviter.hash.data,
            Hash.of(start).data, Hash.of(answer).data, joinerNonce.data, inviterNonce.data
        )
    }

    /// The six digits both screens show, as "123 456".
    static func digits(_ transcript: Hash) -> String {
        let hash = Hash.of(Data("sas".utf8), transcript.data).data
        let n = hash.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) } % 1_000_000
        let digits = String(String(1_000_000 + n).dropFirst())
        return "\(digits.prefix(3)) \(digits.suffix(3))"
    }

    static func joinerProof(_ token: Data, _ transcript: Hash) -> Hash { .hmac(token, Data("J".utf8), transcript.data) }
    static func inviterProof(_ token: Data, _ transcript: Hash) -> Hash { .hmac(token, Data("I".utf8), transcript.data) }
}

/// `syncliko://pair/<base32>`: what a QR code or a pasted link carries.
public struct NetworkInvite: Sendable, Equatable {
    public let key: DeviceKey
    let token: Data
    public let port: UInt16
    public var hosts: [String]

    private static let scheme = "syncliko://pair/"
    private static let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567".utf8)

    init(key: DeviceKey, token: Data = randomData(16), port: UInt16, hosts: [String]) {
        (self.key, self.token, self.port, self.hosts) = (key, token, port, hosts)
    }

    public var url: String {
        var bytes = Data([UInt8(NetworkProtocol.version)]) + key.hash.data + token + Data([UInt8(port >> 8), UInt8(port & 0xFF)])
        for host in hosts where !host.isEmpty && host.utf8.count < 256 && host.utf8.allSatisfy({ $0 < 0x80 }) {
            bytes.append(UInt8(host.utf8.count))
            bytes.append(contentsOf: host.utf8)
        }
        return Self.scheme + Self.base32(bytes)
    }

    public init?(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix(Self.scheme), let b = Self.unbase32(text.dropFirst(Self.scheme.count)), b.count >= 51, b[0] == NetworkProtocol.version,
              let hash = Hash(b[1..<33])
        else { return nil }
        port = UInt16(b[49]) << 8 | UInt16(b[50])
        guard port != 0 else { return nil }
        var hosts: [String] = []
        var rest = b[51...]
        while let length = rest.popFirst() {
            let host = rest.prefix(Int(length))
            guard length > 0, host.count == length, host.allSatisfy({ $0 > 0x20 && $0 < 0x7F }) else { return nil }
            hosts.append(String(decoding: host, as: UTF8.self))
            rest = rest.dropFirst(Int(length))
        }
        key = DeviceKey(hash)
        token = Data(b[33..<49])
        self.hosts = hosts
    }

    private static func base32(_ bytes: Data) -> String {
        var (out, buffer, bits) = ([UInt8](), UInt32(0), 0)
        for byte in bytes {
            buffer = buffer << 8 | UInt32(byte)
            bits += 8
            while bits >= 5 {
                bits -= 5
                out.append(alphabet[Int(buffer >> bits & 31)])
            }
            buffer &= (1 << bits) - 1
        }
        if bits > 0 { out.append(alphabet[Int(buffer << (5 - bits) & 31)]) }
        return String(decoding: out, as: UTF8.self)
    }

    private static func unbase32(_ text: Substring) -> [UInt8]? {
        var (out, buffer, bits) = ([UInt8](), UInt32(0), 0)
        for character in text.utf8 {
            let upper = (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(character) ? character - 32 : character
            guard let value = alphabet.firstIndex(of: upper) else { return nil }
            buffer = buffer << 5 | UInt32(value)
            bits += 5
            if bits >= 8 {
                bits -= 8
                out.append(UInt8(buffer >> bits))
                buffer &= (1 << bits) - 1
            }
        }
        return buffer == 0 && bits < 5 ? out : nil
    }
}

public enum PairingFailure: Error, Sendable, Equatable, CaseIterable {
    /// Not an invite.
    case badInvite
    /// Nobody answered.
    case unreachable
    /// Closed, expired or used already.
    case expired
    case busy
    case declined
    /// Both devices are in networks of their own.
    case twoNetworks
    /// Somebody may be in the middle.
    case suspicious
    case lost
    case notAllowed

    var code: String {
        switch self {
        case .expired: "expired"
        case .busy: "busy"
        case .declined: "declined"
        case .twoNetworks: "twoNetworks"
        case .suspicious: "mismatch"
        default: "failed"
        }
    }

    init(code: String) { self = [.expired, .busy, .declined, .twoNetworks, .suspicious].first { $0.code == code } ?? .lost }
}

/// The steps of a pairing, without the connection it runs on.
struct Pairing: Sendable {
    /// How a device describes itself while pairing.
    struct Card: Sendable, Equatable {
        var name = ""
        var os = ""
        var headless = false
        var net: Hash?
        var devices: UInt32 = 0
    }

    let isJoiner: Bool
    private let how: PairingMethod
    private let me: DeviceKey
    private let peer: DeviceKey
    private let token: Data?
    private let nonce = Hash.random()
    private var theirs: Hash?
    private var commit: Hash
    private var start: Data
    private var answer = Data()
    private var transcript: Hash?
    var mine: Card
    var other = Card()
    var saidYes = false
    var heardYes = false

    /// The joining side: returns the first message as well.
    static func join(_ how: PairingMethod, me: DeviceKey, peer: DeviceKey, token: Data?, mine: Card) -> (Pairing, Message) {
        var pairing = Pairing(isJoiner: true, how: how, me: me, peer: peer, token: token, commit: Hash.of(), start: Data(), mine: mine)
        pairing.commit = PairingMath.commit(joiner: me, inviter: peer, nonce: pairing.nonce)
        let message = Message.pairStart(PairStart(
            commit: pairing.commit.description, devices: mine.devices, headless: mine.headless, how: how.name, name: mine.name,
            net: mine.net?.description, os: mine.os, v: UInt32(NetworkProtocol.version)
        ))
        pairing.start = message.frame.header
        return (pairing, message)
    }

    /// The side whose window is open. `how` is what its user chose.
    static func answer(_ how: PairingMethod, me: DeviceKey, peer: DeviceKey, token: Data?, mine: Card, _ s: PairStart, raw: Data) throws(PairingFailure) -> (Pairing, Message) {
        guard s.how == how.name else { throw .expired }
        guard let commit = Hash(s.commit) else { throw .suspicious }
        var pairing = Pairing(isJoiner: false, how: how, me: me, peer: peer, token: token, commit: commit, start: raw, mine: mine)
        pairing.other = Card(name: s.name, os: s.os, headless: s.headless, net: try net(s.net), devices: s.devices)
        try pairing.checkNetworks()
        let message = Message.pairNonce(PairNonce(
            devices: mine.devices, headless: mine.headless, name: mine.name, net: mine.net?.description, nonce: pairing.nonce.description, os: mine.os
        ))
        pairing.answer = message.frame.header
        return (pairing, message)
    }

    private init(isJoiner: Bool, how: PairingMethod, me: DeviceKey, peer: DeviceKey, token: Data?, commit: Hash, start: Data, mine: Card) {
        (self.isJoiner, self.how, self.me, self.peer, self.token) = (isJoiner, how, me, peer, token)
        (self.commit, self.start, self.mine) = (commit, start, mine)
    }

    /// Both nonces are known.
    private mutating func conclude(_ theirs: Hash) -> Hash {
        self.theirs = theirs
        let result = PairingMath.transcript(
            how, joiner: isJoiner ? me : peer, inviter: isJoiner ? peer : me, start: start, answer: answer,
            joinerNonce: isJoiner ? nonce : theirs, inviterNonce: isJoiner ? theirs : nonce
        )
        transcript = result
        return result
    }

    mutating func received(_ n: PairNonce, raw: Data) throws(PairingFailure) -> Message {
        guard isJoiner, theirs == nil else { throw .suspicious }
        other = Card(name: n.name, os: n.os, headless: n.headless, net: try Self.net(n.net), devices: n.devices)
        try checkNetworks()
        guard let theirs = Hash(n.nonce) else { throw .suspicious }
        answer = raw
        let transcript = conclude(theirs)
        return .pairReveal(PairReveal(nonce: nonce.description, proof: token.map { PairingMath.joinerProof($0, transcript).description }))
    }

    mutating func received(_ r: PairReveal) throws(PairingFailure) -> Message {
        guard !isJoiner, theirs == nil, let theirs = Hash(r.nonce), PairingMath.commit(joiner: peer, inviter: me, nonce: theirs) == commit else { throw .suspicious }
        let transcript = conclude(theirs)
        guard let token else { return .pairPending(PairPending()) }
        guard PairingMath.joinerProof(token, transcript).matches(r.proof.flatMap(unb64)) else { throw .expired }
        return .pairPending(PairPending(proof: PairingMath.inviterProof(token, transcript).description))
    }

    func received(_ p: PairPending) throws(PairingFailure) {
        guard isJoiner, let transcript else { throw .suspicious }
        if let token, !PairingMath.inviterProof(token, transcript).matches(p.proof.flatMap(unb64)) { throw .suspicious }
    }

    var digits: String { transcript.map(PairingMath.digits) ?? "" }
    var isReady: Bool { transcript != nil }

    /// Whether this side adds the other one. With no network yet, the inviting side starts one.
    var adds: Bool {
        switch (mine.net, other.net) {
        case (_?, nil): true
        case (nil, _?): false
        default: !isJoiner
        }
    }

    var confirm: Message { .pairConfirm(PairConfirm(net: mine.net?.description)) }

    private static func net(_ text: String?) throws(PairingFailure) -> Hash? {
        guard let text else { return nil }
        guard let net = Hash(text) else { throw .suspicious }
        return net
    }

    private func checkNetworks() throws(PairingFailure) {
        if let a = mine.net, let b = other.net, a != b { throw .twoNetworks }
    }
}
