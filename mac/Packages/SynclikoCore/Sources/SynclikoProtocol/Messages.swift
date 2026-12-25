import Foundation

public enum Platform: String, Codable, Sendable {
    case macos, android, other

    /// A device of a kind this version doesn't know can still sync.
    public init(from decoder: any Decoder) throws {
        self = Platform(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .other
    }
}

public struct Hello: Codable, Sendable, Equatable {
    public var protocolVersion: Int
    public var deviceId: String
    public var deviceName: String
    public var platform: Platform
    public var appVersion: String
    /// The user paused syncing on this device: it takes no clips for now. Sent again when it changes.
    /// Optional, because versions before 0.4 neither send nor expect it.
    public var paused: Bool?
    /// What this device can do beyond the first version of the protocol (see `Feature`). Absent before 0.5.
    public var features: [String]?
    /// For going over to version 2 (docs/network) without a new pairing; since 0.6. This device's key there: SubjectPublicKeyInfo, base64url.
    public var netKey: String?
    /// Where the Mac listens for version 2.
    public var netPort: Int?
    /// The Mac's network, once it has let this phone in.
    public var net: String?

    public init(protocolVersion: Int = SynclikoProtocol.version, deviceId: String, deviceName: String, platform: Platform, appVersion: String, paused: Bool? = nil, features: [String]? = nil) {
        self.protocolVersion = protocolVersion
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.platform = platform
        self.appVersion = appVersion
        self.paused = paused
        self.features = features
    }

    public func supports(_ feature: String) -> Bool { features?.contains(feature) == true }
}

public struct PairRequest: Codable, Sendable, Equatable {
    public var token: String
    public var deviceId: String
    public var deviceName: String
    public var platform: Platform

    public init(token: String, deviceId: String, deviceName: String, platform: Platform) {
        self.token = token
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.platform = platform
    }
}

public struct PairResult: Codable, Sendable, Equatable {
    public var accepted: Bool
    public var deviceId: String
    public var deviceName: String
    public var reason: String?

    public init(accepted: Bool, deviceId: String, deviceName: String, reason: String? = nil) {
        self.accepted = accepted
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.reason = reason
    }
}

public enum ClipKind: String, Codable, Sendable { case text, url, image }

public struct ClipHeader: Codable, Sendable, Equatable {
    public var id: String
    public var origin: String
    public var createdAt: Int64
    public var kind: ClipKind
    public var mime: String
    public var size: Int
    public var sha256: String
    public var sensitive: Bool

    public init(id: String, origin: String, createdAt: Int64, kind: ClipKind, mime: String, size: Int, sha256: String, sensitive: Bool) {
        self.id = id
        self.origin = origin
        self.createdAt = createdAt
        self.kind = kind
        self.mime = mime
        self.size = size
        self.sha256 = sha256
        self.sensitive = sensitive
    }
}

public struct ClipChunk: Codable, Sendable, Equatable {
    public var id: String
    public var offset: Int
    public init(id: String, offset: Int) {
        self.id = id
        self.offset = offset
    }
}

public struct Ack: Codable, Sendable, Equatable {
    public var id: String
    public init(id: String) { self.id = id }
}

public struct Ping: Codable, Sendable, Equatable {
    public var t: Int64
    public init(t: Int64) { self.t = t }
}

public struct Endpoint: Codable, Sendable, Equatable, Hashable {
    public enum Kind: String, Codable, Sendable {
        case lan, tailscale, bonjour

        /// A kind this version doesn't know is still an address worth trying.
        public init(from decoder: any Decoder) throws {
            self = Kind(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .lan
        }
    }
    public var host: String
    public var port: Int
    public var kind: Kind
    public init(host: String, port: Int, kind: Kind) {
        self.host = host
        self.port = port
        self.kind = kind
    }
}

public struct Endpoints: Codable, Sendable, Equatable {
    public var endpoints: [Endpoint]
    public init(endpoints: [Endpoint]) { self.endpoints = endpoints }
}

public struct ProtocolErrorMessage: Codable, Sendable, Equatable, Error {
    public enum Code: String, Codable, Sendable {
        case version, unauthorized, badFrame, unknownType, tooLarge, hashMismatch, pairingClosed, badToken, rejected

        /// Unknown codes from newer versions still deliver their message.
        public init(from decoder: any Decoder) throws {
            self = Code(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .badFrame
        }
    }
    public var code: Code
    public var message: String
    public init(code: Code, message: String) {
        self.code = code
        self.message = message
    }
}

/// Names in `Hello.features`.
public enum Feature {
    /// Takes files (PROTOCOL.md §7).
    public static let files = "files"
}

/// "I have a file for you." Offered again with the same id after a reconnect.
public struct FileOffer: Codable, Sendable, Equatable {
    public var id: String
    public var name: String
    public var mime: String
    /// Unknown for some sources on Android.
    public var size: Int?

    public init(id: String, name: String, mime: String, size: Int?) {
        self.id = id
        self.name = name
        self.mime = mime
        self.size = size
    }
}

/// A place in a file. As `fileAccept` and `fileProgress`: the bytes the receiver has; as `fileChunk`: where the payload goes.
public struct FilePosition: Codable, Sendable, Equatable {
    public var id: String
    public var offset: Int

    public init(id: String, offset: Int) {
        self.id = id
        self.offset = offset
    }
}

public struct FileEnd: Codable, Sendable, Equatable {
    public var id: String
    public var size: Int
    /// Of the whole file, however many connections it took.
    public var sha256: String

    public init(id: String, size: Int, sha256: String) {
        self.id = id
        self.size = size
        self.sha256 = sha256
    }
}

public struct FileDone: Codable, Sendable, Equatable {
    public var id: String

    public init(id: String) { self.id = id }
}

public struct FileCancel: Codable, Sendable, Equatable {
    public enum Reason: String, Codable, Sendable {
        case cancelled, noSpace, failed

        /// Reasons from newer versions still end the transfer.
        public init(from decoder: any Decoder) throws {
            self = Reason(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .failed
        }
    }

    public var id: String
    public var reason: Reason

    public init(id: String, reason: Reason) {
        self.id = id
        self.reason = reason
    }
}

struct Empty: Codable {}

/// A decoded, typed protocol message.
public enum Message: Sendable, Equatable {
    case hello(Hello)
    case pairRequest(PairRequest)
    case pairResult(PairResult)
    case clip(ClipHeader, Data)
    case clipChunk(ClipChunk, Data)
    case ack(Ack)
    case ping(Ping)
    case pong(Ping)
    case requestLatest
    case endpoints(Endpoints)
    case fileOffer(FileOffer)
    case fileAccept(FilePosition)
    case fileChunk(FilePosition, Data)
    case fileEnd(FileEnd)
    case fileProgress(FilePosition)
    case fileDone(FileDone)
    case fileCancel(FileCancel)
    case error(ProtocolErrorMessage)

    public var type: FrameType {
        switch self {
        case .hello: .hello
        case .pairRequest: .pairRequest
        case .pairResult: .pairResult
        case .clip: .clip
        case .clipChunk: .clipChunk
        case .ack: .ack
        case .ping: .ping
        case .pong: .pong
        case .requestLatest: .requestLatest
        case .endpoints: .endpoints
        case .fileOffer: .fileOffer
        case .fileAccept: .fileAccept
        case .fileChunk: .fileChunk
        case .fileEnd: .fileEnd
        case .fileProgress: .fileProgress
        case .fileDone: .fileDone
        case .fileCancel: .fileCancel
        case .error: .error
        }
    }
}

public enum MessageDecodingError: Error, Equatable, Sendable {
    case unknownType(UInt8)
    case badHeader(FrameType)
}

public enum SynclikoProtocol {
    public static let version = 1
    public static let defaultPort: UInt16 = 47823
    public static let bonjourType = "_syncliko._tcp"
    public static let alpn = "syncliko/1"
    public static let chunkSize = 262_144
    public static let maxClipSize = 20 * 1_048_576
    /// How far a sender of a file may run ahead of what the receiver has written: the most that a clip or a pong
    /// may have to wait behind.
    public static let fileWindow = 2 * 1_048_576
    public static let latestMaxAge: TimeInterval = 120
    public static let pingInterval: TimeInterval = 45
    public static let idleTimeout: TimeInterval = 120

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }()

    static let decoder = JSONDecoder()

    public static func encode(_ message: Message) -> Frame {
        func h<T: Encodable>(_ v: T) -> Data { (try? encoder.encode(v)) ?? Data("{}".utf8) }
        let type = message.type.rawValue
        switch message {
        case .hello(let v): return Frame(rawType: type, header: h(v))
        case .pairRequest(let v): return Frame(rawType: type, header: h(v))
        case .pairResult(let v): return Frame(rawType: type, header: h(v))
        case .clip(let v, let p): return Frame(rawType: type, header: h(v), payload: p)
        case .clipChunk(let v, let p): return Frame(rawType: type, header: h(v), payload: p)
        case .ack(let v): return Frame(rawType: type, header: h(v))
        case .ping(let v), .pong(let v): return Frame(rawType: type, header: h(v))
        case .requestLatest: return Frame(rawType: type, header: h(Empty()))
        case .endpoints(let v): return Frame(rawType: type, header: h(v))
        case .fileOffer(let v): return Frame(rawType: type, header: h(v))
        case .fileAccept(let v), .fileProgress(let v): return Frame(rawType: type, header: h(v))
        case .fileChunk(let v, let p): return Frame(rawType: type, header: h(v), payload: p)
        case .fileEnd(let v): return Frame(rawType: type, header: h(v))
        case .fileDone(let v): return Frame(rawType: type, header: h(v))
        case .fileCancel(let v): return Frame(rawType: type, header: h(v))
        case .error(let v): return Frame(rawType: type, header: h(v))
        }
    }

    public static func decode(_ frame: Frame) throws -> Message {
        guard let type = frame.type else { throw MessageDecodingError.unknownType(frame.rawType) }
        func h<T: Decodable>(_: T.Type) throws -> T {
            do { return try decoder.decode(T.self, from: frame.header) } catch { throw MessageDecodingError.badHeader(type) }
        }
        switch type {
        case .hello: return .hello(try h(Hello.self))
        case .pairRequest: return .pairRequest(try h(PairRequest.self))
        case .pairResult: return .pairResult(try h(PairResult.self))
        case .clip: return .clip(try h(ClipHeader.self), frame.payload)
        case .clipChunk: return .clipChunk(try h(ClipChunk.self), frame.payload)
        case .ack: return .ack(try h(Ack.self))
        case .ping: return .ping(try h(Ping.self))
        case .pong: return .pong(try h(Ping.self))
        case .requestLatest: return .requestLatest
        case .endpoints: return .endpoints(try h(Endpoints.self))
        case .fileOffer: return .fileOffer(try h(FileOffer.self))
        case .fileAccept: return .fileAccept(try h(FilePosition.self))
        case .fileChunk: return .fileChunk(try h(FilePosition.self), frame.payload)
        case .fileEnd: return .fileEnd(try h(FileEnd.self))
        case .fileProgress: return .fileProgress(try h(FilePosition.self))
        case .fileDone: return .fileDone(try h(FileDone.self))
        case .fileCancel: return .fileCancel(try h(FileCancel.self))
        case .error: return .error(try h(ProtocolErrorMessage.self))
        }
    }
}
