import Foundation

public enum DeviceRole: Int, Sendable, Comparable {
    case limited, full
    var name: String { self == .full ? "full" : "limited" }
    public static func < (a: DeviceRole, b: DeviceRole) -> Bool { a.rawValue < b.rawValue }
}

/// Signed statements: "I started this network", "I added this device", "these are out" (§2).
struct Statement: Sendable, Equatable {
    enum Body: Sendable, Equatable {
        case start
        case add(role: DeviceRole, after: Set<Hash>)
        case remove(targets: Set<DeviceKey>, keep: Set<Hash>)
        /// From a newer version. Kept and passed on, but it counts for nothing.
        case unknown
    }

    /// The device a start or an add lets in.
    struct Entry: Sendable, Equatable {
        let key: DeviceKey
        let spki: Data
        let role: DeviceRole
        let name: String
        let os: String
    }

    static let maxLength = 65_536
    private static let context = Data("syncliko-net-2\0".utf8)

    let id: Hash
    let net: Hash
    let by: DeviceKey
    /// The signer's own start or add, by which it may sign. Its own id for a start.
    let via: Hash
    let body: Body
    let entry: Entry?
    /// Exactly what was signed.
    let bytes: Data
    let signature: Data

    var isAdd: Bool { if case .add = body { true } else { false } }
    var isRemoval: Bool { if case .remove = body { true } else { false } }

    func removes(_ key: DeviceKey) -> Bool { if case .remove(let targets, _) = body { targets.contains(key) } else { false } }

    // MARK: - Signing

    static func start(_ signer: Signer, name: String, os: String) throws -> Statement {
        try sign(signer, ["start", b64(signer.spki), cleanName(name), cleanName(os), b64(randomData(16))])
    }

    static func add(_ signer: Signer, net: Hash, via: Hash, spki: Data, role: DeviceRole, after: Set<Hash>, name: String, os: String) throws -> Statement {
        try sign(signer, [
            "add", net.description, signer.key.description, via.description, b64(spki), role.name, list(after), cleanName(name), cleanName(os), b64(randomData(16)),
        ])
    }

    static func remove(_ signer: Signer, net: Hash, via: Hash, targets: Set<DeviceKey>, keep: Set<Hash>) throws -> Statement {
        try sign(signer, ["remove", net.description, signer.key.description, via.description, list(targets.map(\.hash)), list(keep), b64(randomData(16))])
    }

    /// Written by hand: JSONEncoder would escape a slash in a name, and no statement has a backslash.
    private static func sign(_ signer: Signer, _ parts: [String]) throws -> Statement {
        let bytes = Data("[\"\(parts.joined(separator: "\",\""))\"]".utf8)
        guard let statement = Statement(bytes: bytes, signature: try signer.sign(context + bytes)) else { throw CocoaError(.coderInvalidValue) }
        return statement
    }

    private static func list(_ items: some Sequence<Hash>) -> String { items.sorted().map(\.description).joined(separator: ",") }

    private static func unlist(_ text: String) -> Set<Hash>? {
        if text.isEmpty { return [] }
        let items = text.split(separator: ",", omittingEmptySubsequences: false).map { Hash(String($0)) }
        return items.contains(nil) ? nil : Set(items.compactMap(\.self))
    }

    // MARK: - Reading

    /// Reads the bytes. Says nothing about the signature: see `isSigned(by:)`.
    init?(bytes: Data, signature: Data) {
        guard let p = Self.strings(bytes), let kind = p.first else { return nil }
        self.bytes = bytes
        self.signature = signature
        id = .of(bytes)
        if kind == "start" {
            guard p.count >= 5, let spki = unb64(p[1]) else { return nil }
            by = DeviceKey(spki: spki)
            (net, via, body) = (id, id, .start)
            entry = Entry(key: by, spki: spki, role: .full, name: p[2], os: p[3])
            return
        }
        guard p.count >= 4, let net = Hash(p[1]), let by = DeviceKey(p[2]), let via = Hash(p[3]) else { return nil }
        (self.net, self.by, self.via) = (net, by, via)
        switch kind {
        case "add":
            guard p.count >= 10, let spki = unb64(p[4]), p[5] == "full" || p[5] == "limited", let after = Self.unlist(p[6]) else { return nil }
            let role: DeviceRole = p[5] == "full" ? .full : .limited
            body = .add(role: role, after: after)
            entry = Entry(key: DeviceKey(spki: spki), spki: spki, role: role, name: p[7], os: p[8])
        case "remove":
            guard p.count >= 7, let targets = Self.unlist(p[4]), let keep = Self.unlist(p[5]) else { return nil }
            body = .remove(targets: Set(targets.map(DeviceKey.init)), keep: keep)
            entry = nil
        default:
            body = .unknown
            entry = nil
        }
    }

    func isSigned(by spki: Data) -> Bool {
        DeviceKey(spki: spki) == by && PublicKey.verify(spki: spki, message: Self.context + bytes, signature: signature)
    }

    /// A JSON array of strings. Without escapes there is only one way to read it, in any language, but parsers differ in what else they
    /// put up with (a comma at the end, a byte order mark), so this one is our own.
    static func strings(_ data: Data) -> [String]? {
        guard data.count <= maxLength else { return nil }
        let bytes = [UInt8](data)
        var at = 0
        func skipSpace() { while at < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[at]) { at += 1 } }
        func take(_ byte: UInt8) -> Bool {
            skipSpace()
            guard at < bytes.count, bytes[at] == byte else { return false }
            at += 1
            return true
        }
        var out: [String] = []
        guard take(UInt8(ascii: "[")) else { return nil }
        if !take(UInt8(ascii: "]")) {
            repeat {
                guard take(UInt8(ascii: "\"")) else { return nil }
                let start = at
                while at < bytes.count, bytes[at] != UInt8(ascii: "\"") {
                    guard bytes[at] >= 0x20, bytes[at] != UInt8(ascii: "\\") else { return nil }
                    at += 1
                }
                guard at < bytes.count, let text = String(validating: bytes[start..<at], as: UTF8.self) else { return nil }
                at += 1
                out.append(text)
            } while take(UInt8(ascii: ","))
            guard take(UInt8(ascii: "]")) else { return nil }
        }
        skipSpace()
        return at == bytes.count ? out : nil
    }
}

/// Names travel in statements without anything that JSON would escape or a terminal would act on.
func cleanName(_ name: String) -> String {
    var out = String.UnicodeScalarView()
    var length = 0
    let trimmed = name.unicodeScalars.drop { $0.properties.isWhitespace }.reversed().drop { $0.properties.isWhitespace }.reversed()
    for scalar in trimmed where scalar.properties.generalCategory != .control {
        let scalar: Unicode.Scalar = switch scalar {
        case "\"": "'"
        case "\\": "/"
        default: scalar
        }
        length += UTF8.width(scalar)
        if length > 64 { break }
        out.append(scalar)
    }
    return out.isEmpty ? "?" : String(out)
}
