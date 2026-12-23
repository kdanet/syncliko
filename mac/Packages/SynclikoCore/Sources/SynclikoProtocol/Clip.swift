import CryptoKit
import Foundation

/// A complete clipboard item (header + full content).
public struct Clip: Sendable, Equatable, Identifiable {
    public var header: ClipHeader
    public var content: Data

    public var id: String { header.id }
    public var kind: ClipKind { header.kind }
    public var createdAt: Date { Date(timeIntervalSince1970: TimeInterval(header.createdAt) / 1000) }
    public var text: String? { header.kind == .image ? nil : String(data: content, encoding: .utf8) }

    public init(header: ClipHeader, content: Data) {
        self.header = header
        self.content = content
    }

    public static func make(
        kind: ClipKind,
        mime: String,
        content: Data,
        origin: String,
        sensitive: Bool = false,
        id: String = UUID().uuidString,
        createdAt: Date = Date()
    ) -> Clip {
        Clip(
            header: ClipHeader(
                id: id,
                origin: origin,
                createdAt: Int64((createdAt.timeIntervalSince1970 * 1000).rounded()),
                kind: kind,
                mime: mime,
                size: content.count,
                sha256: content.sha256Hex,
                sensitive: sensitive
            ),
            content: content
        )
    }

    public static func text(_ string: String, origin: String, sensitive: Bool = false) -> Clip {
        let isURL = string.isSingleWebURL
        return make(
            kind: isURL ? .url : .text,
            mime: isURL ? "text/uri-list" : "text/plain;charset=utf-8",
            content: Data(string.utf8),
            origin: origin,
            sensitive: sensitive
        )
    }

    /// Splits the clip into a `clip` message followed by `clipChunk` messages (PROTOCOL.md §4).
    public func messages(chunkSize: Int = SynclikoProtocol.chunkSize) -> [Message] {
        (0..<messageCount(chunkSize: chunkSize)).map { message(at: $0, chunkSize: chunkSize) }
    }

    public func messageCount(chunkSize: Int = SynclikoProtocol.chunkSize) -> Int {
        max(1, (content.count + chunkSize - 1) / chunkSize)
    }

    /// The `index`-th of `messages()`, for senders that don't want them all in memory at once.
    public func message(at index: Int, chunkSize: Int = SynclikoProtocol.chunkSize) -> Message {
        let offset = index * chunkSize
        let end = min(offset + chunkSize, content.count)
        let slice = Data(content[content.startIndex + offset ..< content.startIndex + end])
        return index == 0 ? .clip(header, slice) : .clipChunk(ClipChunk(id: header.id, offset: offset), slice)
    }
}

public enum ClipAssemblyError: Error, Equatable, Sendable {
    case tooLarge(Int)
    case unexpectedChunk(id: String, offset: Int)
    case hashMismatch(id: String)
}

/// Reassembles chunked clips from incoming messages, one at a time: a sender that starts a new clip has given
/// up on the one it was sending.
public struct ClipAssembler: Sendable {
    private struct Partial: Sendable {
        var header: ClipHeader
        var data: Data
    }

    private var partial: Partial?

    public init() {}

    /// Feed a `clip` header frame. Returns a complete clip if it fits in one frame.
    public mutating func begin(_ header: ClipHeader, firstChunk: Data) throws -> Clip? {
        partial = nil
        guard header.size >= 0, header.size <= SynclikoProtocol.maxClipSize else { throw ClipAssemblyError.tooLarge(header.size) }
        guard firstChunk.count <= min(header.size, SynclikoProtocol.chunkSize), header.id.count <= 64 else {
            throw ClipAssemblyError.unexpectedChunk(id: header.id, offset: 0)
        }
        var started = Partial(header: header, data: Data())
        // Don't trust the claimed size for allocation; grow as data actually arrives.
        started.data.reserveCapacity(min(header.size, SynclikoProtocol.chunkSize))
        started.data.append(firstChunk)
        return try finishIfComplete(started)
    }

    public mutating func append(_ chunk: ClipChunk, data: Data) throws -> Clip? {
        // Taken out while it grows, so appending doesn't copy what has arrived already.
        guard var current = partial, current.header.id == chunk.id else { throw ClipAssemblyError.unexpectedChunk(id: chunk.id, offset: chunk.offset) }
        partial = nil
        guard current.data.count == chunk.offset, data.count <= SynclikoProtocol.chunkSize,
              current.data.count + data.count <= current.header.size else {
            throw ClipAssemblyError.unexpectedChunk(id: chunk.id, offset: chunk.offset)
        }
        current.data.append(data)
        return try finishIfComplete(current)
    }

    private mutating func finishIfComplete(_ current: Partial) throws -> Clip? {
        if current.data.count < current.header.size {
            partial = current
            return nil
        }
        guard current.data.count == current.header.size, current.data.sha256Hex == current.header.sha256 else {
            throw ClipAssemblyError.hashMismatch(id: current.header.id)
        }
        return Clip(header: current.header, content: current.data)
    }
}

extension Data {
    public var sha256Hex: String {
        SHA256.hash(data: self).map { String(format: "%02x", $0) }.joined()
    }
}

extension String {
    /// True when the trimmed string is exactly one http(s) URL. The same rule as on Android, so a link is a link
    /// whichever device it was copied on.
    var isSingleWebURL: Bool {
        guard utf16.count <= 8_192 else { return false } // not worth scanning megabytes of text for
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        guard let scheme = ["https://", "http://"].first(where: { trimmed.lowercased().hasPrefix($0) }) else { return false }
        let rest = trimmed.dropFirst(scheme.count)
        guard !rest.contains(where: \.isWhitespace) else { return false }
        let authority = rest.prefix { $0 != "/" && $0 != "?" && $0 != "#" }
        let host = (authority.lastIndex(of: "@").map { authority[authority.index(after: $0)...] } ?? authority).prefix { $0 != ":" }
        return !host.isEmpty
    }
}
