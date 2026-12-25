import CryptoKit
import Foundation

/// Protocol v2, a network of devices (docs/network/protocol-draft.md). The reference is linux/crates; shared vectors are in
/// protocol/network-vectors.json.
public enum NetworkProtocol {
    public static let version = 2
    public static let alpn = "syncliko/2"
    public static let defaultPort: UInt16 = 47833
    public static let bonjourType = "_syncliko-net._tcp"
    public static let maxClipSize = 20 * 1_048_576
    /// A copy is delivered while it is younger than this, over all hops together.
    public static let freshness: UInt64 = 120_000
    /// Up to here the content comes with the clip's header, and in pieces of this size otherwise.
    static let chunk = 262_144
}

/// 32 bytes: a SHA-256 or a random number. Ordered by its bytes, as the protocol sorts ids and keys.
public struct Hash: Hashable, Comparable, Sendable, CustomStringConvertible {
    private let a, b, c, d: UInt64

    public init?(_ bytes: some Collection<UInt8>) {
        guard bytes.count == 32 else { return nil }
        self.init(exactly: bytes)
    }

    private init(exactly bytes: some Sequence<UInt8>) {
        var words: [UInt64] = [0, 0, 0, 0]
        for (i, byte) in bytes.enumerated() { words[i / 8] = words[i / 8] << 8 | UInt64(byte) }
        (a, b, c, d) = (words[0], words[1], words[2], words[3])
    }

    public init?(_ text: String) {
        guard let bytes = unb64(text) else { return nil }
        self.init(bytes)
    }

    static func of(_ parts: Data...) -> Hash { of(parts) }

    static func of(_ parts: some Sequence<Data>) -> Hash {
        var hash = SHA256()
        for part in parts { hash.update(data: part) }
        return Hash(exactly: hash.finalize())
    }

    static func hmac(_ key: Data, _ parts: Data...) -> Hash {
        var code = HMAC<SHA256>(key: SymmetricKey(data: key))
        for part in parts { code.update(data: part) }
        return Hash(exactly: code.finalize())
    }

    static func random() -> Hash { Hash(exactly: randomData(32)) }

    public var data: Data {
        var out = Data(capacity: 32)
        for word in [a, b, c, d] { for shift in stride(from: 56, through: 0, by: -8) { out.append(UInt8(truncatingIfNeeded: word >> UInt64(shift))) } }
        return out
    }

    public var description: String { b64(data) }

    public static func < (x: Hash, y: Hash) -> Bool { (x.a, x.b, x.c, x.d) < (y.a, y.b, y.c, y.d) }

    /// Constant-time, for secrets.
    func matches(_ other: Data?) -> Bool {
        guard let other = other.flatMap({ Hash($0) }) else { return false }
        return (a ^ other.a) | (b ^ other.b) | (c ^ other.c) | (d ^ other.d) == 0
    }
}

/// A device: SHA-256 of the public key (SubjectPublicKeyInfo) it uses for TLS.
public struct DeviceKey: Hashable, Comparable, Sendable, CustomStringConvertible, Identifiable {
    public let hash: Hash
    public var id: Hash { hash }

    public init(_ hash: Hash) { self.hash = hash }
    public init?(_ text: String) {
        guard let hash = Hash(text) else { return nil }
        self.hash = hash
    }
    /// Of a public key as SubjectPublicKeyInfo.
    public init(spki: Data) { hash = .of(spki) }

    public var description: String { hash.description }
    /// The first eight characters, for lists in clip headers.
    public var short: String { String(description.prefix(8)) }
    public static func < (x: DeviceKey, y: DeviceKey) -> Bool { x.hash < y.hash }
}

// MARK: - Encodings

/// base64url without padding.
func b64(_ data: Data) -> String {
    String(decoding: data.base64EncodedData().lazy.filter { $0 != UInt8(ascii: "=") }.map {
        switch $0 {
        case UInt8(ascii: "+"): UInt8(ascii: "-")
        case UInt8(ascii: "/"): UInt8(ascii: "_")
        default: $0
        }
    }, as: UTF8.self)
}

/// Takes only what `b64` makes. Foundation also reads the other alphabet and loose bits at the end, and devices have to agree on which
/// statements can be read.
func unb64(_ text: String) -> Data? {
    var plain = text.utf8.map {
        switch $0 {
        case UInt8(ascii: "-"): UInt8(ascii: "+")
        case UInt8(ascii: "_"): UInt8(ascii: "/")
        default: $0
        }
    }
    while !plain.count.isMultiple(of: 4) { plain.append(UInt8(ascii: "=")) }
    guard let data = Data(base64Encoded: Data(plain)), b64(data).utf8.elementsEqual(text.utf8) else { return nil }
    return data
}

func randomData(_ count: Int) -> Data {
    var generator = SystemRandomNumberGenerator()
    return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
}

func hex(_ bytes: some Sequence<UInt8>) -> String {
    let digits = Array("0123456789abcdef".utf8)
    return String(decoding: bytes.flatMap { [digits[Int($0 >> 4)], digits[Int($0 & 15)]] }, as: UTF8.self)
}

// MARK: - Keys

/// Signs with the device's TLS key.
struct Signer: Sendable {
    let privateKey: P384.Signing.PrivateKey
    let spki: Data
    let key: DeviceKey

    init(_ privateKey: P384.Signing.PrivateKey = .init()) {
        self.privateKey = privateKey
        spki = PublicKey.p384Prefix + privateKey.publicKey.x963Representation
        key = DeviceKey(spki: spki)
    }

    func sign(_ message: Data) throws -> Data { try privateKey.signature(for: message).derRepresentation }
}

enum PublicKey {
    /// What precedes the point in the SubjectPublicKeyInfo of a P-384 key.
    static let p384Prefix = Data([
        0x30, 0x76, 0x30, 0x10, 0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01, 0x06, 0x05, 0x2B, 0x81, 0x04, 0x00, 0x22, 0x03, 0x62, 0x00,
    ])

    /// Whether this version can check what the key signs.
    static func isUsable(_ spki: Data) -> Bool { point(spki) != nil }

    private static func point(_ spki: Data) -> P384.Signing.PublicKey? {
        guard spki.starts(with: p384Prefix), spki.count == p384Prefix.count + 97 else { return nil }
        return try? P384.Signing.PublicKey(x963Representation: spki.dropFirst(p384Prefix.count))
    }

    /// Checks a DER signature. The kind of key is read from the SPKI; one this version doesn't know verifies nothing.
    static func verify(spki: Data, message: Data, signature: Data) -> Bool {
        guard let key = point(spki),
              let signature = try? P384.Signing.ECDSASignature(derRepresentation: signature)
        else { return false }
        return key.isValidSignature(signature, for: message)
    }
}
