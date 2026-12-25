import Foundation

/// The local API: what the command line asks Syncliko on the same computer, and what it answers. JSON, one object per line, over a socket that
/// only its owner can open. The same as linux/crates/cli/src/api.rs, name for name.
public enum LocalRequest: Sendable, Equatable {
    case status
    /// Opens a pairing window and follows the pairing: `invite`, `compare`, then `done` or `error`.
    case pair(nearby: Bool = false, limited: Bool? = nil)
    /// Joins with an invite, or a device from `nearby` by its key.
    case join(invite: String? = nil, key: String? = nil, limited: Bool? = nil)
    /// The answer to `compare`, on the same connection.
    case answer(Bool)
    case nearby
    case remove([String])
    /// "These are mine": devices that dropped out with the one that had added them.
    case adopt([String])
    case leave
    case startOver
    case turn(String, on: Bool)
    case pause(Bool)
    case copy(Data, mime: String? = nil, secret: Bool = false, to: [String] = [])
    case paste(ask: Bool = false)
    case give(String, yes: Bool)
    case send(path: String, to: String)
    case allowFile(String)
    case cancelFile(String)
    /// Every event from now on.
    case watch
}

public enum LocalAnswer: Sendable, Equatable {
    case ok
    case error(code: String, message: String)
    case status(LocalStatus)
    /// Empty if there is no code: the devices find each other.
    case invite(String)
    case compare(digits: String, name: String, os: String, devices: Int, adds: Bool, limited: Bool)
    case done(name: String)
    case nearby([NearbyDevice])
    case sent(devices: Int)
    case transfer(id: String)
    case clip(ClipInfo, apply: Bool)
    // Events only
    case changed
    case offered(ClipInfo)
    case asked(key: String, name: String)
    case file(FileInfo)
    case joined(name: String, by: String)
    case removed(by: String)
    case delivered(id: String, to: String)
    case notice(String)
}

public struct LocalStatus: Codable, Sendable, Equatable {
    public var key: String
    public var name: String
    public var port: UInt16
    public var paused: Bool
    public var limited: Bool
    public var networks: [String]
    public var devices: [DeviceInfo]
    public var orphans: [DeviceInfo]

    public init(key: String, name: String, port: UInt16, paused: Bool, limited: Bool, networks: [String], devices: [DeviceInfo], orphans: [DeviceInfo]) {
        (self.key, self.name, self.port, self.paused, self.limited) = (key, name, port, paused, limited)
        (self.networks, self.devices, self.orphans) = (networks, devices, orphans)
    }
}

public struct DeviceInfo: Codable, Sendable, Equatable {
    public var key: String
    public var name: String
    public var os: String
    /// `connected`, `overlay`, `paused`, `off` or `away`.
    public var state: String
    public var limited: Bool
    public var addedBy: String?
    /// ms since 1970, 0 for never.
    public var seen: UInt64
    public var on: Bool
    public var informed: Bool
    public var networks: [String]

    public init(key: String, name: String, os: String, state: String, limited: Bool = false, addedBy: String? = nil, seen: UInt64 = 0, on: Bool = true,
                informed: Bool = true, networks: [String] = []) {
        (self.key, self.name, self.os, self.state, self.limited) = (key, name, os, state, limited)
        (self.addedBy, self.seen, self.on, self.informed, self.networks) = (addedBy, seen, on, informed, networks)
    }

    public var isConnected: Bool { ["connected", "overlay"].contains(state) }
}

public struct ClipInfo: Codable, Sendable, Equatable {
    public var id: String
    /// `text`, `url` or `image`.
    public var kind: String
    public var mime: String
    public var secret: Bool
    public var copiedAt: Int64
    public var from: String
    public var data: Data

    public init(id: String, kind: String, mime: String, secret: Bool, copiedAt: Int64, from: String, data: Data) {
        (self.id, self.kind, self.mime, self.secret, self.copiedAt, self.from, self.data) = (id, kind, mime, secret, copiedAt, from, data)
    }
}

public struct FileInfo: Sendable, Equatable {
    public var id: String
    public var peer: String
    public var name: String
    public var size: UInt64?
    public var bytes: UInt64
    public var sending: Bool
    /// `waiting`, `asking`, `moving`, `done` or `failed`.
    public var state: String
    /// Where a received one is.
    public var path: String?
    public var error: String?

    public init(id: String, peer: String, name: String, size: UInt64?, bytes: UInt64, sending: Bool, state: String, path: String? = nil, error: String? = nil) {
        (self.id, self.peer, self.name, self.size, self.bytes) = (id, peer, name, size, bytes)
        (self.sending, self.state, self.path, self.error) = (sending, state, path, error)
    }
}

/// Travels as `[key, name]`.
public struct NearbyDevice: Codable, Sendable, Equatable {
    public var key: String
    public var name: String

    public init(key: String, name: String) { (self.key, self.name) = (key, name) }

    public init(from decoder: any Decoder) throws {
        var pair = try decoder.unkeyedContainer()
        (key, name) = (try pair.decode(String.self), try pair.decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var pair = encoder.unkeyedContainer()
        try pair.encode(key)
        try pair.encode(name)
    }
}

// MARK: - Finding a device

public struct DeviceNotFound: Error, Equatable {
    public let message: String
    public init(message: String) { self.message = message }
}

extension Sequence<DeviceInfo> {
    /// A device by its key, the beginning of it, or its name.
    public func find(_ wanted: String) throws(DeviceNotFound) -> DeviceInfo {
        if let device = first(where: { $0.key == wanted }) { return device }
        let low = wanted.lowercased()
        var found = filter { $0.name.lowercased() == low }
        if found.isEmpty { found = filter { $0.name.lowercased().contains(low) || (wanted.count >= 4 && $0.key.hasPrefix(wanted)) } }
        switch found.count {
        case 1: return found[0]
        case 0: throw DeviceNotFound(message: "no device called “\(wanted)”")
        default: throw DeviceNotFound(message: "several devices match “\(wanted)”; use the key from `syncliko devices --json`")
        }
    }
}

// MARK: - JSON

/// Every message as a line. `Data` is in base64 with padding, which is what both sides mean by default.
public enum LocalJSON {
    public static func line(_ message: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(message) + [0x0A]
    }

    public static func decode<T: Decodable>(_ type: T.Type, _ line: Data) throws -> T { try JSONDecoder().decode(type, from: line) }

    /// What is wrong with a line, in a few words.
    public static func text(_ error: any Error) -> String {
        switch error as? DecodingError {
        case .keyNotFound(let key, _): "“\(key.stringValue)” is missing"
        case .typeMismatch(_, let context), .valueNotFound(_, let context), .dataCorrupted(let context):
            context.codingPath.isEmpty ? context.debugDescription : "“\(context.codingPath.map(\.stringValue).joined(separator: "."))”: \(context.debugDescription)"
        default: "\(error)"
        }
    }
}

extension LocalRequest: Codable {
    private enum Key: String, CodingKey { case `do`, nearby, limited, invite, key, yes, keys, on, data, mime, secret, to, ask, path, id }

    private enum Verb: String, Codable {
        case status, pair, join, answer, nearby, remove, adopt, leave, startOver, `switch`, pause, copy, paste, give, send, allowFile, cancelFile, watch
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        func string(_ key: Key) throws -> String { try c.decode(String.self, forKey: key) }
        func bool(_ key: Key) throws -> Bool { try c.decode(Bool.self, forKey: key) }
        /// Absent means no.
        func flag(_ key: Key) throws -> Bool { c.contains(key) ? try bool(key) : false }
        func list(_ key: Key) throws -> [String] { try c.decode([String].self, forKey: key) }
        self = switch try c.decode(Verb.self, forKey: .do) {
        case .status: .status
        case .pair: .pair(nearby: try flag(.nearby), limited: try c.decodeIfPresent(Bool.self, forKey: .limited))
        case .join: .join(invite: try c.decodeIfPresent(String.self, forKey: .invite), key: try c.decodeIfPresent(String.self, forKey: .key),
                          limited: try c.decodeIfPresent(Bool.self, forKey: .limited))
        case .answer: .answer(try bool(.yes))
        case .nearby: .nearby
        case .remove: .remove(try list(.keys))
        case .adopt: .adopt(try list(.keys))
        case .leave: .leave
        case .startOver: .startOver
        case .switch: .turn(try string(.key), on: try bool(.on))
        case .pause: .pause(try bool(.on))
        case .copy: .copy(try c.decode(Data.self, forKey: .data), mime: try c.decodeIfPresent(String.self, forKey: .mime), secret: try flag(.secret),
                          to: c.contains(.to) ? try list(.to) : [])
        case .paste: .paste(ask: try flag(.ask))
        case .give: .give(try string(.key), yes: try bool(.yes))
        case .send: .send(path: try string(.path), to: try string(.to))
        case .allowFile: .allowFile(try string(.id))
        case .cancelFile: .cancelFile(try string(.id))
        case .watch: .watch
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: Key.self)
        func verb(_ verb: Verb) throws { try c.encode(verb, forKey: .do) }
        switch self {
        case .status: try verb(.status)
        case .pair(let nearby, let limited):
            try verb(.pair)
            try c.encode(nearby, forKey: .nearby)
            try c.encode(limited, forKey: .limited)
        case .join(let invite, let key, let limited):
            try verb(.join)
            try c.encode(invite, forKey: .invite)
            try c.encode(key, forKey: .key)
            try c.encode(limited, forKey: .limited)
        case .answer(let yes):
            try verb(.answer)
            try c.encode(yes, forKey: .yes)
        case .nearby: try verb(.nearby)
        case .remove(let keys):
            try verb(.remove)
            try c.encode(keys, forKey: .keys)
        case .adopt(let keys):
            try verb(.adopt)
            try c.encode(keys, forKey: .keys)
        case .leave: try verb(.leave)
        case .startOver: try verb(.startOver)
        case .turn(let key, let on):
            try verb(.switch)
            try c.encode(key, forKey: .key)
            try c.encode(on, forKey: .on)
        case .pause(let on):
            try verb(.pause)
            try c.encode(on, forKey: .on)
        case .copy(let data, let mime, let secret, let to):
            try verb(.copy)
            try c.encode(data, forKey: .data)
            try c.encode(mime, forKey: .mime)
            try c.encode(secret, forKey: .secret)
            try c.encode(to, forKey: .to)
        case .paste(let ask):
            try verb(.paste)
            try c.encode(ask, forKey: .ask)
        case .give(let key, let yes):
            try verb(.give)
            try c.encode(key, forKey: .key)
            try c.encode(yes, forKey: .yes)
        case .send(let path, let to):
            try verb(.send)
            try c.encode(path, forKey: .path)
            try c.encode(to, forKey: .to)
        case .allowFile(let id):
            try verb(.allowFile)
            try c.encode(id, forKey: .id)
        case .cancelFile(let id):
            try verb(.cancelFile)
            try c.encode(id, forKey: .id)
        case .watch: try verb(.watch)
        }
    }
}

extension LocalAnswer: Codable {
    private enum Key: String, CodingKey {
        case `is`, message, code, url, digits, name, os, devices, adds, limited, id, apply, key, peer, size, bytes, sending, state, path, error, by, to
    }

    private enum Kind: String, Codable {
        case ok, error, status, invite, compare, done, nearby, sent, transfer, clip, changed, offered, asked, file, joined, removed, delivered, notice
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        func string(_ key: Key) throws -> String { try c.decode(String.self, forKey: key) }
        func bool(_ key: Key) throws -> Bool { try c.decode(Bool.self, forKey: key) }
        self = switch try c.decode(Kind.self, forKey: .is) {
        case .ok: .ok
        case .error: .error(code: try c.decodeIfPresent(String.self, forKey: .code) ?? "", message: try string(.message))
        case .status: .status(try LocalStatus(from: decoder))
        case .invite: .invite(try string(.url))
        case .compare: .compare(digits: try string(.digits), name: try string(.name), os: try string(.os), devices: try c.decode(Int.self, forKey: .devices),
                                adds: try bool(.adds), limited: try bool(.limited))
        case .done: .done(name: try string(.name))
        case .nearby: .nearby(try c.decode([NearbyDevice].self, forKey: .devices))
        case .sent: .sent(devices: try c.decode(Int.self, forKey: .devices))
        case .transfer: .transfer(id: try string(.id))
        case .clip: .clip(try ClipInfo(from: decoder), apply: try bool(.apply))
        case .changed: .changed
        case .offered: .offered(try ClipInfo(from: decoder))
        case .asked: .asked(key: try string(.key), name: try string(.name))
        case .file: .file(FileInfo(id: try string(.id), peer: try string(.peer), name: try string(.name), size: try c.decodeIfPresent(UInt64.self, forKey: .size),
                                   bytes: try c.decode(UInt64.self, forKey: .bytes), sending: try bool(.sending), state: try string(.state),
                                   path: try c.decodeIfPresent(String.self, forKey: .path), error: try c.decodeIfPresent(String.self, forKey: .error)))
        case .joined: .joined(name: try string(.name), by: try string(.by))
        case .removed: .removed(by: try string(.by))
        case .delivered: .delivered(id: try string(.id), to: try string(.to))
        case .notice: .notice(try string(.message))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: Key.self)
        func kind(_ kind: Kind) throws { try c.encode(kind, forKey: .is) }
        switch self {
        case .ok: try kind(.ok)
        case .error(let code, let message):
            try kind(.error)
            try c.encode(message, forKey: .message)
            try c.encode(code, forKey: .code)
        case .status(let status):
            try kind(.status)
            try status.encode(to: encoder)
        case .invite(let url):
            try kind(.invite)
            try c.encode(url, forKey: .url)
        case .compare(let digits, let name, let os, let devices, let adds, let limited):
            try kind(.compare)
            try c.encode(digits, forKey: .digits)
            try c.encode(name, forKey: .name)
            try c.encode(os, forKey: .os)
            try c.encode(devices, forKey: .devices)
            try c.encode(adds, forKey: .adds)
            try c.encode(limited, forKey: .limited)
        case .done(let name):
            try kind(.done)
            try c.encode(name, forKey: .name)
        case .nearby(let devices):
            try kind(.nearby)
            try c.encode(devices, forKey: .devices)
        case .sent(let devices):
            try kind(.sent)
            try c.encode(devices, forKey: .devices)
        case .transfer(let id):
            try kind(.transfer)
            try c.encode(id, forKey: .id)
        case .clip(let clip, let apply):
            try kind(.clip)
            try clip.encode(to: encoder)
            try c.encode(apply, forKey: .apply)
        case .changed: try kind(.changed)
        case .offered(let clip):
            try kind(.offered)
            try clip.encode(to: encoder)
        case .asked(let key, let name):
            try kind(.asked)
            try c.encode(key, forKey: .key)
            try c.encode(name, forKey: .name)
        case .file(let file):
            try kind(.file)
            try c.encode(file.id, forKey: .id)
            try c.encode(file.peer, forKey: .peer)
            try c.encode(file.name, forKey: .name)
            try c.encode(file.size, forKey: .size)
            try c.encode(file.bytes, forKey: .bytes)
            try c.encode(file.sending, forKey: .sending)
            try c.encode(file.state, forKey: .state)
            try c.encode(file.path, forKey: .path)
            try c.encode(file.error, forKey: .error)
        case .joined(let name, let by):
            try kind(.joined)
            try c.encode(name, forKey: .name)
            try c.encode(by, forKey: .by)
        case .removed(let by):
            try kind(.removed)
            try c.encode(by, forKey: .by)
        case .delivered(let id, let to):
            try kind(.delivered)
            try c.encode(id, forKey: .id)
            try c.encode(to, forKey: .to)
        case .notice(let message):
            try kind(.notice)
            try c.encode(message, forKey: .message)
        }
    }
}
