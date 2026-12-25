import Foundation

/// Clips and their order (§7).
struct ClipHeader: Codable, Sendable, Equatable {
    /// ms since copying, set when the frame is written.
    var age: UInt64 = 0
    var createdAt: Int64
    var id: String
    /// `text`, `url` or `image`.
    var kind: String
    var mime: String
    var net = ""
    /// Keys it is addressed to; nil for all.
    var only: [String]?
    var origin: String
    var sensitive: Bool
    var sha256: String
    var size: UInt64
    var stamp: UInt64 = 0
    /// Who has it, gets it directly or shouldn't get it: first characters of their keys.
    @Field var to: [String] = []
}

/// Text as it travels: LF line ends.
func wireText(_ text: String) -> String {
    guard text.utf8.contains(0x0D) else { return text }
    var out: [UInt8] = []
    var afterReturn = false
    for byte in text.utf8 {
        if byte == 0x0D { out.append(0x0A) } else if !(byte == 0x0A && afterReturn) { out.append(byte) }
        afterReturn = byte == 0x0D
    }
    return String(decoding: out, as: UTF8.self)
}

/// True if the trimmed text is a single web link; the same rule on every platform.
func isLink(_ text: String) -> Bool {
    guard text.utf8.count <= 32_768, text.utf16.count <= 8_192 else { return false }
    let scalars = text.unicodeScalars.drop { $0.properties.isWhitespace }
    guard let end = scalars.lastIndex(where: { !$0.properties.isWhitespace }) else { return false }
    let link = scalars[...end]
    guard let scheme = ["https://", "http://"].first(where: { link.count >= $0.count && String(link.prefix($0.count)).lowercased() == $0 }) else { return false }
    let rest = link.dropFirst(scheme.count)
    if rest.contains(where: \.properties.isWhitespace) { return false }
    let authority = rest.prefix { !["/", "?", "#"].contains($0) }
    let place = authority.lastIndex(of: "@").map { authority[authority.index(after: $0)...] } ?? authority
    return !place.prefix { $0 != ":" }.isEmpty
}

/// Which copy is the current one. `running` is a clock in ms that doesn't stop while the device sleeps.
struct ClipOrder: Sendable {
    /// Greater values are a protocol error: beyond 2^53 JSON parsers disagree.
    static let maxStamp: UInt64 = 1 << 52

    private struct Copy {
        var stamp: UInt64
        let origin: String
        let id: String
        let at: UInt64
    }

    private(set) var highest: UInt64 = 0
    private var copy: Copy?

    init(highest: UInt64 = 0) { _ = learn(highest) }

    /// A copy made here: its stamp is above every stamp seen before.
    mutating func copied(_ id: String, origin: String, wall: UInt64, running: UInt64) -> UInt64 {
        highest = max(wall, highest + 1)
        copy = Copy(stamp: highest, origin: origin, id: id, at: running)
        return highest
    }

    /// Learnt from a header or a hello. False: out of range, a protocol error.
    mutating func learn(_ stamp: UInt64) -> Bool {
        if stamp > Self.maxStamp { return false }
        highest = max(highest, stamp)
        return true
    }

    /// Whether a received clip goes on the clipboard; otherwise only to Recent.
    mutating func received(_ stamp: UInt64, origin: String, id: String, age: UInt64, running: UInt64) -> Bool {
        _ = learn(stamp)
        if let copy, copy.id == id || !Self.isGreater(stamp, origin, than: copy.stamp, copy.origin) { return false }
        copy = Copy(stamp: stamp, origin: origin, id: id, at: running.less(age))
        return true
    }

    func current(_ running: UInt64) -> Current? {
        copy.map { Current(age: running.less($0.at), id: $0.id, origin: $0.origin, stamp: $0.stamp) }
    }

    /// nil if `id` isn't the current copy.
    func stamp(of id: String) -> UInt64? { copy?.id == id ? copy?.stamp : nil }

    /// What was current in `old` is so again. Nobody else gets the stamps used since.
    mutating func takeBack(to old: ClipOrder) { copy = old.copy }

    /// The same clip came with a greater stamp: its holder raised it.
    mutating func raised(_ id: String, to stamp: UInt64) {
        guard let copy, copy.id == id, copy.stamp < stamp, learn(stamp) else { return }
        self.copy?.stamp = stamp
    }

    /// On a new connection: if our copy is the younger one but has the lower stamp, a clock is wrong and ours moves up.
    /// Returns the new stamp then. The other side does the same with the roles swapped.
    mutating func settle(_ theirs: Current?, _ running: UInt64) -> UInt64? {
        guard let copy, let theirs, theirs.id != copy.id, running.less(copy.at) + 1000 < theirs.age,
              Self.isGreater(theirs.stamp, theirs.origin, than: copy.stamp, copy.origin)
        else { return nil }
        highest += 1
        self.copy?.stamp = highest
        return highest
    }

    /// Origins are compared by their bytes, like everywhere; String's own order depends on Unicode.
    private static func isGreater(_ stamp: UInt64, _ origin: String, than otherStamp: UInt64, _ otherOrigin: String) -> Bool {
        stamp != otherStamp ? stamp > otherStamp : otherOrigin.utf8.lexicographicallyPrecedes(origin.utf8)
    }
}

extension UInt64 {
    /// The difference, but never below zero: clocks and other devices may say anything.
    func less(_ other: UInt64) -> UInt64 { self > other ? self - other : 0 }
}
