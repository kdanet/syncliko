import Foundation
import struct SynclikoProtocol.Frame

/// A header field that may be missing: other versions leave out what they don't know.
@propertyWrapper
struct Field<Value: Codable & Sendable & Equatable & Blank>: Codable, Sendable, Equatable {
    var wrappedValue: Value
    init(wrappedValue: Value) { self.wrappedValue = wrappedValue }
    init(from decoder: any Decoder) throws { wrappedValue = try decoder.singleValueContainer().decode(Value.self) }
    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(wrappedValue)
    }
}

/// What a missing field stands for.
protocol Blank { static var blank: Self { get } }
extension String: Blank { static var blank: String { "" } }
extension Bool: Blank { static var blank: Bool { false } }
extension UInt64: Blank { static var blank: UInt64 { 0 } }
extension UInt32: Blank { static var blank: UInt32 { 0 } }
extension UInt16: Blank { static var blank: UInt16 { 0 } }
extension Array: Blank { static var blank: [Element] { [] } }

extension KeyedDecodingContainer {
    /// Picked by the synthesized `init(from:)` of every header below.
    func decode<Value>(_: Field<Value>.Type, forKey key: Key) throws -> Field<Value> {
        try decodeIfPresent(Field<Value>.self, forKey: key) ?? Field(wrappedValue: .blank)
    }
}

// MARK: - Headers (§4–§8). Numbers from others may have any value: compare them, but don't calculate without a limit.

struct Current: Codable, Sendable, Equatable {
    var age: UInt64
    var id: String
    var origin: String
    var stamp: UInt64
}

struct Hello: Codable, Sendable, Equatable {
    @Field var appVersion = ""
    var current: Current?
    @Field var deviceName = ""
    @Field var features: [String] = []
    @Field var highest: UInt64 = 0
    @Field var images: [String] = []
    @Field var mode = ""
    @Field var now: UInt64 = 0
    @Field var os = ""
    @Field var protocolVersion: UInt32 = 0
    @Field var run = ""
    @Field var seq: UInt64 = 0
}

/// The first two messages of a pairing carry the same description of the sender.
struct PairStart: Codable, Sendable, Equatable {
    @Field var commit = ""
    @Field var devices: UInt32 = 0
    @Field var headless = false
    @Field var how = ""
    @Field var name = ""
    var net: String?
    @Field var os = ""
    @Field var v: UInt32 = 0
}

struct PairNonce: Codable, Sendable, Equatable {
    @Field var devices: UInt32 = 0
    @Field var headless = false
    @Field var name = ""
    var net: String?
    @Field var nonce = ""
    @Field var os = ""
}

struct PairReveal: Codable, Sendable, Equatable {
    @Field var nonce = ""
    var proof: String?
}

struct PairPending: Codable, Sendable, Equatable { var proof: String? }
struct PairConfirm: Codable, Sendable, Equatable { var net: String? }
struct Reason: Codable, Sendable, Equatable { @Field var reason = "" }
struct ItemID: Codable, Sendable, Equatable { @Field var id = "" }

struct Ack: Codable, Sendable, Equatable {
    @Field var device = ""
    @Field var id = ""
}

/// A place in a clip or a file.
struct At: Codable, Sendable, Equatable {
    @Field var id = ""
    @Field var offset: UInt64 = 0
}

struct Ping: Codable, Sendable, Equatable { @Field var t: UInt64 = 0 }

struct RequestLatest: Codable, Sendable, Equatable {
    @Field var any = false
    @Field var since: UInt64 = 0
}

struct AskClip: Codable, Sendable, Equatable { @Field var command = "" }

struct Endpoint: Codable, Sendable, Equatable, Hashable, Blank {
    @Field var host = ""
    @Field var kind = ""
    @Field var port: UInt16 = 0
    static var blank: Endpoint { Endpoint() }
}

struct Peer: Codable, Sendable, Equatable {
    @Field var endpoints: [Endpoint] = []
    @Field var key = ""
    @Field var name = ""
    @Field var os = ""
    @Field var seen: UInt64 = 0
}

struct Peers: Codable, Sendable, Equatable { @Field var peers: [Peer] = [] }

struct NetSummary: Codable, Sendable, Equatable {
    @Field var count: UInt32 = 0
    @Field var digest = ""
    @Field var net = ""
}

struct NetState: Codable, Sendable, Equatable { @Field var nets: [NetSummary] = [] }
struct NetStatement: Codable, Sendable, Equatable { @Field var sig = "" }
struct NetInvite: Codable, Sendable, Equatable { @Field var net = "" }
struct Empty: Codable, Sendable, Equatable {}

struct FileOffer: Codable, Sendable, Equatable {
    @Field var id = ""
    @Field var mime = ""
    @Field var name = ""
    var size: UInt64?
}

struct FileEnd: Codable, Sendable, Equatable {
    @Field var id = ""
    @Field var sha256 = ""
    @Field var size: UInt64 = 0
}

struct FileCancel: Codable, Sendable, Equatable {
    @Field var id = ""
    @Field var reason = ""
}

struct ErrorMessage: Codable, Sendable, Equatable {
    @Field var code = ""
    @Field var message = ""
}

extension Field: Hashable where Value: Hashable {}

// MARK: - Messages

enum Message: Sendable, Equatable {
    case hello(Hello)
    case pairStart(PairStart), pairNonce(PairNonce), pairReveal(PairReveal), pairPending(PairPending), pairConfirm(PairConfirm), pairAbort(Reason)
    case bye(Reason)
    case clip(ClipHeader, Data), clipChunk(At, Data), ack(Ack), want(At)
    case ping(Ping), pong(Ping)
    case requestLatest(RequestLatest), askClip(AskClip)
    case fileOffer(FileOffer), fileAccept(At), fileChunk(At, Data), fileEnd(FileEnd), fileProgress(At), fileDone(ItemID), fileCancel(FileCancel)
    case netState(NetState), netStatement(NetStatement, Data), netDone, peers(Peers), netInvite(NetInvite)
    case error(ErrorMessage)

    enum BadFrame: Error, Equatable { case unknownType(UInt8), header(UInt8) }

    static func error(_ code: String, _ message: String) -> Message { .error(ErrorMessage(code: code, message: message)) }

    var frame: Frame {
        func make(_ type: UInt8, _ header: some Encodable, _ payload: Data = Data()) -> Frame {
            // Strings and numbers always encode.
            Frame(rawType: type, header: (try? Self.encoder.encode(header)) ?? Data("{}".utf8), payload: payload)
        }
        return switch self {
        case .hello(let h): make(0x01, h)
        case .pairStart(let h): make(0x04, h)
        case .pairNonce(let h): make(0x05, h)
        case .pairReveal(let h): make(0x06, h)
        case .pairPending(let h): make(0x07, h)
        case .pairConfirm(let h): make(0x08, h)
        case .pairAbort(let h): make(0x09, h)
        case .bye(let h): make(0x0A, h)
        case .clip(let h, let p): make(0x10, h, p)
        case .clipChunk(let h, let p): make(0x11, h, p)
        case .ack(let h): make(0x12, h)
        case .want(let h): make(0x13, h)
        case .ping(let h): make(0x20, h)
        case .pong(let h): make(0x21, h)
        case .requestLatest(let h): make(0x30, h)
        case .askClip(let h): make(0x32, h)
        case .fileOffer(let h): make(0x40, h)
        case .fileAccept(let h): make(0x41, h)
        case .fileChunk(let h, let p): make(0x42, h, p)
        case .fileEnd(let h): make(0x43, h)
        case .fileProgress(let h): make(0x44, h)
        case .fileDone(let h): make(0x45, h)
        case .fileCancel(let h): make(0x46, h)
        case .netState(let h): make(0x50, h)
        case .netStatement(let h, let p): make(0x51, h, p)
        case .netDone: make(0x52, Empty())
        case .peers(let h): make(0x53, h)
        case .netInvite(let h): make(0x54, h)
        case .error(let h): make(0x7F, h)
        }
    }

    init(_ f: Frame) throws(BadFrame) {
        func read<Header: Decodable>(_: Header.Type = Header.self) throws(BadFrame) -> Header {
            do { return try Self.decoder.decode(Header.self, from: f.header) } catch { throw .header(f.rawType) }
        }
        switch f.rawType {
        case 0x01: self = .hello(try read())
        case 0x04: self = .pairStart(try read())
        case 0x05: self = .pairNonce(try read())
        case 0x06: self = .pairReveal(try read())
        case 0x07: self = .pairPending(try read())
        case 0x08: self = .pairConfirm(try read())
        case 0x09: self = .pairAbort(try read())
        case 0x0A: self = .bye(try read())
        case 0x10: self = .clip(try read(), f.payload)
        case 0x11: self = .clipChunk(try read(), f.payload)
        case 0x12: self = .ack(try read())
        case 0x13: self = .want(try read())
        case 0x20: self = .ping(try read())
        case 0x21: self = .pong(try read())
        case 0x30: self = .requestLatest(try read())
        case 0x32: self = .askClip(try read())
        case 0x40: self = .fileOffer(try read())
        case 0x41: self = .fileAccept(try read())
        case 0x42: self = .fileChunk(try read(), f.payload)
        case 0x43: self = .fileEnd(try read())
        case 0x44: self = .fileProgress(try read())
        case 0x45: self = .fileDone(try read())
        case 0x46: self = .fileCancel(try read())
        case 0x50: self = .netState(try read())
        case 0x51: self = .netStatement(try read(), f.payload)
        case 0x52: self = .netDone
        case 0x53: self = .peers(try read())
        case 0x54: self = .netInvite(try read())
        case 0x7F: self = .error(try read())
        default: throw .unknownType(f.rawType)
        }
    }

    private static let encoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()
    private static let decoder = JSONDecoder()
}
